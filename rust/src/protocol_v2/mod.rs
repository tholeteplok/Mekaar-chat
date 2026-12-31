//! Modul internal Fase 0 Protokol v2 (PQC + Ratchet, *Thick Rust, Thin Dart*).
//!
//! Belum diekspos ke FFI Dart (`rust/src/api/`) sampai seluruh 7 Gerbang Fase 0
//! dinyatakan lulus.
//! - Fase 0A: uji asap Gerbang 5 (host Windows + Android cross-check).
//! - Fase 0B: prototipe pure Rust Gerbang 1–4 + `proptest` (`pq_layer`, `store`, `engine`).
//! - Fase 0C: prototipe pure Rust Gerbang 6–7 (`media_v2`, `contracts`, `v2_self_keys`).
//! - Fase 1A: porting Sender Keys grup 5-state atomik di `redb` (`group_sender_keys`).
//! - Fase 1B: hardening `engine`/`pq_layer` (Quick Win D-10, safety number, prekey pool, ACVP/fuzz).

#![allow(dead_code)]

pub(crate) mod contracts;
pub(crate) mod engine;
pub(crate) mod group_sender_keys;
pub(crate) mod media_v2;
pub(crate) mod pq_layer;
pub(crate) mod store;

#[cfg(test)]
mod tests {
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::sync::Arc;

    use proptest::prelude::*;
    use rand::RngCore;
    use redb::{Database, ReadableDatabase, ReadableTable, TableDefinition};
    use vodozemac::olm::{Account, OlmMessage, Session, SessionConfig, SessionPickle};

    use super::contracts::{
        open_self_message, seal_self_message, DeviceEpochRegistry, V2Payload, V2PayloadEnvelope,
    };
    use super::engine::{ProtocolEngine, VodozemacPqEngine};
    use super::group_sender_keys::{
        GroupMessageEnvelope, GroupSenderKeyEngine, GROUP_MAX_SKIPPED_KEYS,
        GROUP_ROTATION_MAX_DAYS_MS, GROUP_ROTATION_MAX_MESSAGES,
    };
    use super::media_v2::{
        decrypt_file_mkst_v2, encrypt_file_mkst_v2, matches_migration_128_rls,
        v2_media_object_name, v2_media_url, MediaAttachmentV2, MKST_V2_PADDING_BLOCK,
    };
    use super::pq_layer::{open_outer, seal_outer, V2EnvelopeHeader, V2WireEnvelope};
    use super::store::CryptoStore;

    static NEXT_TMP_ID: AtomicU64 = AtomicU64::new(1);

    fn temp_db_path(label: &str) -> PathBuf {
        let id = NEXT_TMP_ID.fetch_add(1, Ordering::Relaxed);
        std::env::temp_dir().join(format!(
            "mekaar_v2_{label}_{}_{id}.redb",
            std::process::id()
        ))
    }

    fn cleanup_db(path: &PathBuf) {
        let _ = std::fs::remove_file(path);
    }

    fn new_peer(user_id: &str, key_byte: u8) -> (PathBuf, Arc<CryptoStore>, VodozemacPqEngine) {
        let path = temp_db_path(user_id);
        cleanup_db(&path);
        let store = Arc::new(CryptoStore::open(&path, [key_byte; 32]).unwrap());
        let engine = VodozemacPqEngine::open_or_create(user_id, store.clone()).unwrap();
        (path, store, engine)
    }

    // ── Fase 0A: Uji asap Gerbang 5 (host + Android cross-check) ──────────

    #[test]
    fn gate5_smoke_vodozemac_olm_roundtrip_and_serde_pickle() {
        let alice = Account::new();
        let mut bob = Account::new();
        bob.generate_one_time_keys(1);

        let bob_id_key = bob.curve25519_key();
        let bob_otk = *bob
            .one_time_keys()
            .values()
            .next()
            .expect("Bob harus memiliki one-time key");

        let mut alice_session = alice
            .create_outbound_session(SessionConfig::version_1(), bob_id_key, bob_otk)
            .expect("Alice gagal membuat outbound session");

        let plaintext = b"mekaar-v2-gate5-olm-smoke";
        let encrypted = alice_session
            .encrypt(plaintext)
            .expect("Alice gagal mengenkripsi pesan");
        let prekey_msg = match &encrypted {
            OlmMessage::PreKey(m) => m,
            OlmMessage::Normal(_) => panic!("Pesan pertama harus bertipe PreKey"),
        };
        let inbound = bob
            .create_inbound_session(
                SessionConfig::version_1(),
                alice.curve25519_key(),
                prekey_msg,
            )
            .expect("Bob gagal membuat inbound session");

        assert_eq!(inbound.plaintext, plaintext);

        let pickle_key = [0xA5u8; 32];
        let alice_pickle = alice_session.pickle().encrypt(&pickle_key);
        let restored = Session::from_pickle(
            SessionPickle::from_encrypted(&alice_pickle, &pickle_key)
                .expect("Gagal mendekripsi SessionPickle"),
        );

        let followup = restored.session_id();
        assert_eq!(followup, alice_session.session_id());

        let alice_json =
            serde_json::to_string(&alice.pickle()).expect("Serialisasi AccountPickle");
        let _alice_restored = Account::from_pickle(
            serde_json::from_str(&alice_json).expect("Deserialisasi AccountPickle"),
        );
    }

    #[test]
    fn gate5_smoke_libcrux_mlkem768_roundtrip() {
        let mut rng = rand::thread_rng();
        let mut kg_rand = [0u8; 64];
        let mut enc_rand = [0u8; 32];
        rng.fill_bytes(&mut kg_rand);
        rng.fill_bytes(&mut enc_rand);

        let kp = libcrux_ml_kem::mlkem768::generate_key_pair(kg_rand);
        assert_eq!(kp.public_key().as_slice().len(), 1184);

        let (ct, ss_alice) = libcrux_ml_kem::mlkem768::encapsulate(kp.public_key(), enc_rand);
        assert_eq!(ct.as_slice().len(), 1088);

        let ss_bob = libcrux_ml_kem::mlkem768::decapsulate(kp.private_key(), &ct);
        assert_eq!(ss_alice.len(), 32);
        assert_eq!(ss_alice, ss_bob);
    }

    #[test]
    fn gate5_smoke_redb_acid_roundtrip() {
        const STATE_TABLE: TableDefinition<&str, &[u8]> = TableDefinition::new("v2_smoke_state");
        let db_path = temp_db_path("gate5_redb");
        cleanup_db(&db_path);

        let db = Database::create(&db_path).expect("Gagal membuat DB redb sementara");
        let write_txn = db.begin_write().expect("Gagal memulai write transaction");
        {
            let mut table = write_txn
                .open_table(STATE_TABLE)
                .expect("Gagal membuka tabel redb");
            table
                .insert("session:alice:bob", b"encrypted-pickle-blob".as_slice())
                .expect("Gagal menulis ke redb");
        }
        write_txn.commit().expect("Gagal commit write transaction");

        let read_txn = db.begin_read().expect("Gagal memulai read transaction");
        let table = read_txn
            .open_table(STATE_TABLE)
            .expect("Gagal membuka tabel read redb");
        let value = table
            .get("session:alice:bob")
            .expect("Gagal membaca redb")
            .expect("Entry redb harus ada");
        assert_eq!(value.value(), b"encrypted-pickle-blob");

        drop(value);
        drop(table);
        drop(read_txn);
        drop(db);
        cleanup_db(&db_path);
    }

    // ── Fase 0B: Gerbang 1–4 + Proptest ───────────────────────────────────

    #[test]
    fn gate1_atomic_pickle_commit_and_abort_preserves_prior_state() {
        let (alice_path, alice_store, alice) = new_peer("alice", 0x11);
        let (bob_path, _bob_store, bob) = new_peer("bob", 0x22);

        let bob_bundle = bob.export_signed_bundle("bob-dev-1", 1).unwrap();
        alice.init_outbound_session(&bob_bundle, false).unwrap();

        let original_acc = alice_store.load_account("alice").unwrap().unwrap();
        let original_sess = alice_store.load_session("bob").unwrap().unwrap();

        // Ubah serial di memori lalu abort transaksi sebelum commit -> state lama wajib utuh.
        let mut modified_acc = alice_store.load_account("alice").unwrap().unwrap();
        modified_acc.bundle_serial = 999;
        let mut modified_sess = alice_store.load_session("bob").unwrap().unwrap();
        modified_sess.last_bundle_serial = 999;

        alice_store
            .save_account_and_session_aborted_for_test("alice", &modified_acc, "bob", &modified_sess)
            .unwrap();

        let after_abort_acc = alice_store.load_account("alice").unwrap().unwrap();
        let after_abort_sess = alice_store.load_session("bob").unwrap().unwrap();
        assert_eq!(after_abort_acc.bundle_serial, original_acc.bundle_serial);
        assert_eq!(after_abort_sess.last_bundle_serial, original_sess.last_bundle_serial);

        // Commit normal -> keduanya terbarui atomik.
        alice_store
            .save_account_and_session("alice", &modified_acc, "bob", &modified_sess)
            .unwrap();
        assert_eq!(alice_store.load_account("alice").unwrap().unwrap().bundle_serial, 999);
        assert_eq!(alice_store.load_session("bob").unwrap().unwrap().last_bundle_serial, 999);

        drop(alice);
        drop(bob);
        drop(alice_store);
        drop(_bob_store);
        cleanup_db(&alice_path);
        cleanup_db(&bob_path);
    }

    #[test]
    fn gate2_glare_simultaneous_prekey_decrypts_both_inflight_and_converges() {
        // Jalankan hingga teruji kedua arah (pemenang < kalah) secara deterministik.
        let (a_path, a_store, alice) = new_peer("alice-glare", 0x31);
        let (b_path, b_store, bob) = new_peer("bob-glare", 0x32);

        let a_id = alice.local_identity().unwrap();
        let b_id = bob.local_identity().unwrap();
        let a_bundle = alice.export_signed_bundle("a-dev-1", 1).unwrap();
        let b_bundle = bob.export_signed_bundle("b-dev-1", 1).unwrap();

        // Glare: keduanya menginisiasi outbound & mengirim PreKey sebelum pesan lawan tiba.
        alice.init_outbound_session(&b_bundle, false).unwrap();
        bob.init_outbound_session(&a_bundle, false).unwrap();

        let a_open = alice
            .encrypt_message("bob-glare", "room-normal", b"halo dari alice (glare)")
            .unwrap();
        let b_open = bob
            .encrypt_message("alice-glare", "room-normal", b"halo dari bob (glare)")
            .unwrap();
        assert!(a_open.header.olm_is_prekey);
        assert!(b_open.header.olm_is_prekey);

        // KEDUA pesan in-flight wajib terbaca (0 pesan hilang).
        let bob_got = bob
            .decrypt_envelope("m-a-open", "alice-glare", &a_id, &a_open)
            .unwrap();
        let alice_got = alice
            .decrypt_envelope("m-b-open", "bob-glare", &b_id, &b_open)
            .unwrap();
        assert_eq!(bob_got, b"halo dari alice (glare)");
        assert_eq!(alice_got, b"halo dari bob (glare)");

        // Konvergensi: pihak pemenang (IK_X25519 lebih kecil) tetap menjadi initiator
        // setelah glare, dan pesan balasan dari pemenang terbaca oleh pihak kalah.
        let (winner_id, loser_id, winner_eng, loser_eng, winner_user, loser_user) =
            if a_id.x25519 < b_id.x25519 {
                (&a_id, &b_id, &alice, &bob, "alice-glare", "bob-glare")
            } else {
                (&b_id, &a_id, &bob, &alice, "bob-glare", "alice-glare")
            };
        let _ = loser_id;
        let loser_sess = loser_eng.load_peer_session(winner_user).unwrap().unwrap();
        assert_eq!(loser_sess.initiator, *winner_id);

        let followup = winner_eng
            .encrypt_message(loser_user, "room-normal", b"konvergen pasca glare")
            .unwrap();
        let loser_got_followup = loser_eng
            .decrypt_envelope("m-followup", winner_user, winner_id, &followup)
            .unwrap();
        assert_eq!(loser_got_followup, b"konvergen pasca glare");

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn gate3_transcript_binding_cross_binding_rollback_and_dual_room_aad() {
        let (a_path, a_store, alice) = new_peer("alice-g3", 0x41);
        let (b_path, b_store, bob) = new_peer("bob-g3", 0x42);

        let a_id = alice.local_identity().unwrap();
        let b_id = bob.local_identity().unwrap();
        let mut b_bundle = bob.export_signed_bundle("b-dev-1", 1).unwrap();

        // 1. Cross-binding: mutasi X25519 tanpa tanda tangan ulang -> wajib ditolak.
        let orig_x = b_bundle.identity.x25519;
        b_bundle.identity.x25519[0] ^= 0xFF;
        assert!(alice.init_outbound_session(&b_bundle, false).is_err());
        b_bundle.identity.x25519 = orig_x;

        // 2. Rollback serial bundle -> wajib ditolak sesudah serial lebih tinggi tersimpan.
        let mut b_bundle_v2 = bob.export_signed_bundle("b-dev-1", 1).unwrap();
        assert!(b_bundle_v2.serial > b_bundle.serial);
        alice.init_outbound_session(&b_bundle_v2, false).unwrap();
        assert!(alice.init_outbound_session(&b_bundle, false).is_err());
        b_bundle_v2.signature[0] ^= 0x01;
        assert!(alice.init_outbound_session(&b_bundle_v2, false).is_err());

        // 3. Dual-room D-16 B: room 'normal' & 'guardian' berbagi 1 sesi peer_user_id.
        let m_normal = alice
            .encrypt_message("bob-g3", "room-normal", b"pesan normal")
            .unwrap();
        let m_guardian = alice
            .encrypt_message("bob-g3", "room-guardian", b"pesan guardian")
            .unwrap();

        // Cross-room replay: mengubah room_id di header wajib gagal AEAD.
        let mut replayed = m_normal.clone();
        replayed.header.room_id = "room-guardian".to_string();
        assert!(bob.decrypt_envelope("m-replay", "alice-g3", &a_id, &replayed).is_err());

        assert_eq!(
            bob.decrypt_envelope("m-n1", "alice-g3", &a_id, &m_normal).unwrap(),
            b"pesan normal"
        );
        assert_eq!(
            bob.decrypt_envelope("m-g1", "alice-g3", &a_id, &m_guardian).unwrap(),
            b"pesan guardian"
        );

        // 4. Rotasi acknowledged PQ epoch + jendela (current_epoch, previous_epoch).
        let inflight_old_epoch = alice
            .encrypt_message("bob-g3", "room-normal", b"inflight epoch 1")
            .unwrap();
        assert_eq!(inflight_old_epoch.header.pq_epoch, 1);

        alice.initiate_pq_rekey("bob-g3").unwrap();
        let rekey_offer = alice
            .encrypt_message("bob-g3", "room-normal", b"rekey offer")
            .unwrap();
        assert!(rekey_offer.header.pq_ephemeral_pk.is_some());
        assert_eq!(
            bob.decrypt_envelope("m-rk1", "alice-g3", &a_id, &rekey_offer)
                .unwrap(),
            b"rekey offer"
        );
        assert_eq!(bob.load_peer_session("alice-g3").unwrap().unwrap().pq_state.current_epoch, 2);
        assert_eq!(bob.load_peer_session("alice-g3").unwrap().unwrap().pq_state.previous_epoch, Some(1));

        // Pesan in-flight dari epoch 1 masih terbaca selama previous_epoch aktif.
        assert_eq!(
            bob.decrypt_envelope("m-inflight1", "alice-g3", &a_id, &inflight_old_epoch)
                .unwrap(),
            b"inflight epoch 1"
        );

        // Bob membalas pada epoch 2 -> Alice naik ke epoch 2, menjaga previous_epoch dalam jendela (F-6).
        let bob_reply_ep2 = bob
            .encrypt_message("alice-g3", "room-normal", b"balasan epoch 2")
            .unwrap();
        assert_eq!(bob_reply_ep2.header.pq_epoch, 2);
        assert_eq!(
            alice
                .decrypt_envelope("m-b-ep2", "bob-g3", &b_id, &bob_reply_ep2)
                .unwrap(),
            b"balasan epoch 2"
        );
        let a_pq = alice.load_peer_session("bob-g3").unwrap().unwrap().pq_state;
        assert_eq!(a_pq.current_epoch, 2);
        assert_eq!(a_pq.previous_epoch, Some(1));
        assert_eq!(a_pq.outbound_pq_ct, None);

        // Alice mengirim konfirmasi epoch 2 -> Bob menghentikan outbound_pq_ct & tetap menjaga previous_epoch (F-6/F-7).
        let a_ack_ep2 = alice
            .encrypt_message("bob-g3", "room-guardian", b"ack epoch 2")
            .unwrap();
        assert_eq!(a_ack_ep2.header.pq_ack_epoch, Some(2));
        assert_eq!(
            bob.decrypt_envelope("m-a-ack2", "alice-g3", &a_id, &a_ack_ep2)
                .unwrap(),
            b"ack epoch 2"
        );
        let b_pq = bob.load_peer_session("alice-g3").unwrap().unwrap().pq_state;
        assert_eq!(b_pq.current_epoch, 2);
        assert_eq!(b_pq.previous_epoch, Some(1));
        assert_eq!(b_pq.outbound_pq_ct, None);

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn gate4_two_phase_staging_crash_before_ack_is_idempotent_and_no_message_loss() {
        let (a_path, a_store, alice) = new_peer("alice-g4", 0x51);
        let (b_path, b_store, bob) = new_peer("bob-g4", 0x52);

        let a_id = alice.local_identity().unwrap();
        let b_bundle = bob.export_signed_bundle("b-dev-1", 1).unwrap();
        alice.init_outbound_session(&b_bundle, false).unwrap();

        let env = alice
            .encrypt_message("bob-g4", "room-normal", b"jangan sampai hilang saat crash")
            .unwrap();
        let first = bob
            .decrypt_envelope("msg-crash-1", "alice-g4", &a_id, &env)
            .unwrap();
        assert_eq!(first, b"jangan sampai hilang saat crash");

        // Simulasi crash OS: tutup & buka ulang DB redb sebelum ack_message_persisted.
        drop(bob);
        drop(b_store);

        let b_store_reopened = Arc::new(CryptoStore::open(&b_path, [0x52; 32]).unwrap());
        let bob_reopened = VodozemacPqEngine::open_or_create("bob-g4", b_store_reopened.clone()).unwrap();

        let retry = bob_reopened
            .decrypt_envelope("msg-crash-1", "alice-g4", &a_id, &env)
            .unwrap();
        assert_eq!(retry, b"jangan sampai hilang saat crash");

        // Setelah ack, staging harus terhapus permanen.
        assert!(bob_reopened
            .ack_message_persisted("alice-g4", "room-normal", "msg-crash-1")
            .unwrap());
        assert!(!bob_reopened
            .ack_message_persisted("alice-g4", "room-normal", "msg-crash-1")
            .unwrap());
        assert!(b_store_reopened.list_staged_keys().unwrap().is_empty());

        drop(alice);
        drop(bob_reopened);
        drop(a_store);
        drop(b_store_reopened);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    // ── Fase 0C: Gerbang 6 & 7 ────────────────────────────────────────────

    fn temp_media_path(label: &str) -> PathBuf {
        let id = NEXT_TMP_ID.fetch_add(1, Ordering::Relaxed);
        std::env::temp_dir().join(format!(
            "mekaar_v2_media_{label}_{}_{id}.bin",
            std::process::id()
        ))
    }

    fn expected_padded_plaintext_size(orig_size: u64) -> u64 {
        let block = MKST_V2_PADDING_BLOCK as u64;
        if orig_size == 0 {
            block
        } else {
            let rem = orig_size % block;
            if rem == 0 {
                orig_size
            } else {
                orig_size + (block - rem)
            }
        }
    }

    #[test]
    fn gate6_mkst_v2_streaming_16kb_padding_sha256_and_media_url_rls_contract() {
        let key = [0xA5u8; 32];
        let cases: &[usize] = &[0, 13, 16_384, 65_536, 150_000];

        for &len in cases {
            let in_path = temp_media_path(&format!("in_{len}"));
            let ct_path = temp_media_path(&format!("ct_{len}"));
            let out_path = temp_media_path(&format!("out_{len}"));

            let original: Vec<u8> = (0..len).map(|i| ((i * 31 + 7) % 256) as u8).collect();
            std::fs::write(&in_path, &original).unwrap();

            let enc = encrypt_file_mkst_v2(&in_path, &ct_path, &key).unwrap();
            assert_eq!(enc.orig_size, len as u64);
            assert_eq!(enc.padded_plaintext_size % (MKST_V2_PADDING_BLOCK as u64), 0);
            assert!(enc.padded_plaintext_size >= MKST_V2_PADDING_BLOCK as u64);
            assert_eq!(
                enc.padded_plaintext_size,
                expected_padded_plaintext_size(len as u64)
            );

            let dec_len =
                decrypt_file_mkst_v2(&ct_path, &out_path, &key, &enc.ciphertext_hash).unwrap();
            assert_eq!(dec_len, len as u64);
            let recovered = std::fs::read(&out_path).unwrap();
            assert_eq!(recovered, original);

            // Uji fail-closed pada kasus multi-chunk (150_000 B).
            if len == 150_000 {
                let fail_out = temp_media_path("fail_out");

                // 1. expected_ciphertext_hash dipalsukan.
                let mut bad_hash = enc.ciphertext_hash;
                bad_hash[0] ^= 0xFF;
                assert!(decrypt_file_mkst_v2(&ct_path, &fail_out, &key, &bad_hash).is_err());
                assert!(!fail_out.exists(), "output parsial harus dihapus saat hash gagal");

                // 2. Byte ciphertext diubah.
                let tampered_ct = temp_media_path("tampered_ct");
                let mut raw = std::fs::read(&ct_path).unwrap();
                let mid = raw.len() / 2;
                raw[mid] ^= 0x01;
                std::fs::write(&tampered_ct, &raw).unwrap();
                assert!(
                    decrypt_file_mkst_v2(&tampered_ct, &fail_out, &key, &enc.ciphertext_hash)
                        .is_err()
                );
                assert!(!fail_out.exists(), "output parsial harus dihapus saat MAC gagal");
                cleanup_db(&tampered_ct);

                // 3. Berkas ciphertext terpotong (truncation).
                let trunc_ct = temp_media_path("trunc_ct");
                let mut raw = std::fs::read(&ct_path).unwrap();
                raw.truncate(raw.len() - 500);
                std::fs::write(&trunc_ct, &raw).unwrap();
                assert!(
                    decrypt_file_mkst_v2(&trunc_ct, &fail_out, &key, &enc.ciphertext_hash).is_err()
                );
                assert!(!fail_out.exists(), "output parsial harus dihapus saat terpotong");
                cleanup_db(&trunc_ct);

                // 4. Byte tambahan setelah chunk terakhir.
                let trail_ct = temp_media_path("trail_ct");
                let mut raw = std::fs::read(&ct_path).unwrap();
                raw.push(0x00);
                std::fs::write(&trail_ct, &raw).unwrap();
                assert!(
                    decrypt_file_mkst_v2(&trail_ct, &fail_out, &key, &enc.ciphertext_hash).is_err()
                );
                assert!(!fail_out.exists(), "output parsial harus dihapus saat trailing byte");
                cleanup_db(&trail_ct);
            }

            cleanup_db(&in_path);
            cleanup_db(&ct_path);
            cleanup_db(&out_path);
        }

        // Validasi kontrak RLS Migrasi 128 (`strpos(media_url, '/chat-media/' || object_name) > 0`).
        let uuid = "550e8400-e29b-41d4-a716-446655440000";
        let obj = v2_media_object_name(uuid);
        assert_eq!(obj, "blobs/550e8400-e29b-41d4-a716-446655440000.bin");

        let rel_url = v2_media_url("", uuid);
        assert_eq!(rel_url, "/chat-media/blobs/550e8400-e29b-41d4-a716-446655440000.bin");
        assert!(matches_migration_128_rls(&rel_url, &obj));

        let full_url =
            v2_media_url("https://proj.supabase.co/storage/v1/object/authenticated", uuid);
        assert!(matches_migration_128_rls(&full_url, &obj));
        assert!(!matches_migration_128_rls("/other-bucket/blobs/x.bin", &obj));
        assert!(!matches_migration_128_rls(&full_url, "blobs/other.bin"));
    }

    #[test]
    fn gate7_self_device_aead_append_only_events_and_single_device_epoch() {
        // 1. Jalur v2-self: persist lintas buka-ulang DB & isolasi AAD lintas room/user.
        let self_path = temp_db_path("v2_self");
        cleanup_db(&self_path);
        let blob = {
            let store = CryptoStore::open(&self_path, [0x77u8; 32]).unwrap();
            let ct =
                seal_self_message(&store, "alice", "room-saved", b"catatan pribadi").unwrap();
            let pt = open_self_message(&store, "alice", "room-saved", &ct).unwrap();
            assert_eq!(pt, b"catatan pribadi");
            assert!(open_self_message(&store, "alice", "room-other", &ct).is_err());
            assert!(open_self_message(&store, "bob", "room-saved", &ct).is_err());
            ct
        };
        {
            let reopened = CryptoStore::open(&self_path, [0x77u8; 32]).unwrap();
            let pt = open_self_message(&reopened, "alice", "room-saved", &blob).unwrap();
            assert_eq!(pt, b"catatan pribadi");
        }
        cleanup_db(&self_path);

        // 2. Event kontrol & konten append-only melalui VodozemacPqEngine 1:1.
        let (a_path, a_store, alice) = new_peer("g7-alice", 0x81);
        let (b_path, b_store, bob) = new_peer("g7-bob", 0x82);
        let a_id = alice.local_identity().unwrap();
        let b_bundle = bob.export_signed_bundle("bob-dev-1", 1).unwrap();
        alice.init_outbound_session(&b_bundle, false).unwrap();

        let events = vec![
            V2Payload::Text {
                body: "Halo Bob".to_string(),
                reply_to_id: Some("msg-0".to_string()),
            },
            V2Payload::Media {
                attachment: MediaAttachmentV2 {
                    media_url: "/chat-media/blobs/test-uuid.bin".to_string(),
                    object_name: "blobs/test-uuid.bin".to_string(),
                    media_key: [0x11u8; 32],
                    ciphertext_hash: [0x22u8; 32],
                    cipher_format: "mkst-v2".to_string(),
                    orig_size: 42_000,
                    mime: "image/jpeg".to_string(),
                    file_name: "foto.jpg".to_string(),
                },
                caption: Some("Dokumen".to_string()),
                reply_to_id: None,
            },
            V2Payload::Reaction {
                target_message_id: "msg-1".to_string(),
                emoji: "👍".to_string(),
                remove: false,
            },
            V2Payload::Edit {
                target_message_id: "msg-1".to_string(),
                new_body: "Halo Bob (revisi)".to_string(),
                edited_at_ms: 1_766_244_000_000,
            },
            V2Payload::LiveLocationUpdate {
                session_id: "loc-1".to_string(),
                lat: -6.2088,
                lng: 106.8456,
                accuracy_m: 12.5,
                expires_at_ms: 1_766_247_600_000,
                updated_at_ms: 1_766_244_000_000,
                is_active: true,
            },
        ];

        for (i, payload) in events.into_iter().enumerate() {
            let encoded = V2PayloadEnvelope::new(payload.clone())
                .encode_json()
                .unwrap();
            let env = alice
                .encrypt_message("g7-bob", "room-normal", &encoded)
                .unwrap();
            let msg_id = format!("g7-msg-{i}");
            let dec_bytes = bob
                .decrypt_envelope(&msg_id, "g7-alice", &a_id, &env)
                .unwrap();
            let decoded = V2PayloadEnvelope::decode_json(&dec_bytes).unwrap();
            assert_eq!(decoded.v, 2);
            assert_eq!(decoded.payload, payload);
            assert!(bob
                .ack_message_persisted("g7-alice", "room-normal", &msg_id)
                .unwrap());
        }

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);

        // 3. Penegakan single-active-device (`device_epoch` monotonik).
        let mut reg = DeviceEpochRegistry::new();
        assert!(reg.verify_active_device("alice", "dev-1", 1).is_err());

        let e1 = reg.register_device("alice", "dev-1");
        assert_eq!(e1, 1);
        assert!(reg.verify_active_device("alice", "dev-1", 1).is_ok());
        assert!(!reg.is_revoked("alice", "dev-1"));

        // Registrasi ulang perangkat aktif bersifat idempoten.
        assert_eq!(reg.register_device("alice", "dev-1"), 1);

        // Login perangkat baru menaikkan epoch & mencabut perangkat lama.
        let e2 = reg.register_device("alice", "dev-2");
        assert_eq!(e2, 2);
        assert!(reg.is_revoked("alice", "dev-1"));
        assert!(reg.verify_active_device("alice", "dev-1", 1).is_err());
        assert!(reg.verify_active_device("alice", "dev-1", 2).is_err());
        assert!(reg.verify_active_device("alice", "dev-2", 1).is_err());
        assert!(reg.verify_active_device("alice", "dev-2", 2).is_ok());
    }

    // ── Fase 5B: Microbenchmark Release (jalankan eksplisit dengan --ignored) ─

    #[test]
    #[ignore]
    fn phase5b_benchmark_pqc_ratchet_mkst_v2_and_argon2() {
        use std::time::Instant;

        use libcrux_ml_kem::mlkem768;

        use crate::api::memory_guard::{
            derive_legacy_vault_key_hex_19m, derive_vault_key_hex_64m,
        };

        // 1. ML-KEM-768 keygen / encaps / decaps (50 iterasi)
        let iters = 50u32;
        let t0 = Instant::now();
        let mut last_kp = None;
        for i in 0..iters {
            let mut seed = [0u8; 64];
            seed[0] = i as u8;
            last_kp = Some(mlkem768::generate_key_pair(seed));
        }
        let kg_avg_us = t0.elapsed().as_micros() as f64 / iters as f64;
        let kp = last_kp.unwrap();

        let t1 = Instant::now();
        let mut last_ct = None;
        for i in 0..iters {
            let mut seed = [0u8; 32];
            seed[0] = i as u8;
            let (ct, _) = mlkem768::encapsulate(kp.public_key(), seed);
            last_ct = Some(ct);
        }
        let enc_avg_us = t1.elapsed().as_micros() as f64 / iters as f64;
        let ct = last_ct.unwrap();

        let t2 = Instant::now();
        for _ in 0..iters {
            let _ = mlkem768::decapsulate(kp.private_key(), &ct);
        }
        let dec_avg_us = t2.elapsed().as_micros() as f64 / iters as f64;

        // 2. Olm + PQ 1:1 round-trip (50 iterasi)
        let (a_path, a_store, alice) = new_peer("bench-a", 0xD1);
        let (b_path, b_store, bob) = new_peer("bench-b", 0xD2);
        let a_id = alice.local_identity().unwrap();
        let b_bundle = bob.export_signed_bundle("bench-dev", 1).unwrap();
        alice.init_outbound_session(&b_bundle, false).unwrap();
        let payload = vec![0x42u8; 256];
        let t3 = Instant::now();
        for i in 0..iters {
            let env = alice
                .encrypt_message("bench-b", "room-bench", &payload)
                .unwrap();
            let msg_id = format!("bench-m-{i}");
            let _ = bob
                .decrypt_envelope(&msg_id, "bench-a", &a_id, &env)
                .unwrap();
            let _ = bob
                .ack_message_persisted("bench-a", "room-bench", &msg_id)
                .unwrap();
        }
        let olm_pq_rt_ms = t3.elapsed().as_secs_f64() * 1000.0 / iters as f64;
        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);

        // 3. MKST v2 streaming 1 MiB encrypt + decrypt
        let in_path = temp_media_path("bench_1m_in");
        let ct_path = temp_media_path("bench_1m_ct");
        let out_path = temp_media_path("bench_1m_out");
        let data_1m = vec![0x5Au8; 1024 * 1024];
        std::fs::write(&in_path, &data_1m).unwrap();
        let media_key = [0x99u8; 32];
        let t4 = Instant::now();
        let enc_res = encrypt_file_mkst_v2(&in_path, &ct_path, &media_key).unwrap();
        let mkst_enc_ms = t4.elapsed().as_secs_f64() * 1000.0;
        let t5 = Instant::now();
        let _ =
            decrypt_file_mkst_v2(&ct_path, &out_path, &media_key, &enc_res.ciphertext_hash)
                .unwrap();
        let mkst_dec_ms = t5.elapsed().as_secs_f64() * 1000.0;
        cleanup_db(&in_path);
        cleanup_db(&ct_path);
        cleanup_db(&out_path);

        // 4. Argon2id 19 MiB vs 64 MiB
        let salt = vec![0x12u8; 16];
        let t6 = Instant::now();
        let _ = derive_legacy_vault_key_hex_19m("123456".to_string(), salt.clone()).unwrap();
        let argon19_ms = t6.elapsed().as_secs_f64() * 1000.0;
        let t7 = Instant::now();
        let _ = derive_vault_key_hex_64m("123456".to_string(), salt).unwrap();
        let argon64_ms = t7.elapsed().as_secs_f64() * 1000.0;

        println!("BENCH_MLKEM768_KEYGEN_US={kg_avg_us:.1}");
        println!("BENCH_MLKEM768_ENCAPS_US={enc_avg_us:.1}");
        println!("BENCH_MLKEM768_DECAPS_US={dec_avg_us:.1}");
        println!("BENCH_OLM_PQ_RT_MS={olm_pq_rt_ms:.2}");
        println!("BENCH_MKST_V2_1M_ENC_MS={mkst_enc_ms:.2}");
        println!("BENCH_MKST_V2_1M_DEC_MS={mkst_dec_ms:.2}");
        println!("BENCH_ARGON2_19M_MS={argon19_ms:.2}");
        println!("BENCH_ARGON2_64M_MS={argon64_ms:.2}");
    }

    // ── Fase 1B: D-10 SDP Signature, Safety Number, Prekey Pool, ACVP & Fuzz ─

    #[test]
    fn phase1b_sdp_dtls_signature_safety_number_and_prekey_refill() {
        let (a_path, a_store, alice) = new_peer("p1b-alice", 0xB1);
        let (b_path, b_store, bob) = new_peer("p1b-bob", 0xB2);
        let a_id = alice.local_identity().unwrap();
        let b_id = bob.local_identity().unwrap();

        // Wave 4: tanda tangan envelope SDP v2 kanonis (mekaar-v2-call-sdp-v2).
        use crate::protocol_v2::pq_layer;
        let base_payload = pq_layer::CallSdpV2Payload {
            sender_id: "p1b-alice".to_string(),
            receiver_id: "p1b-bob".to_string(),
            room_id: "room-1".to_string(),
            call_id: "call-12345".to_string(),
            call_type: "video".to_string(),
            role: 1,
            sdp_seq: 0,
            bundle_epoch: 1,
            bundle_serial: 1,
            sdp_sha256: [0x11u8; 32],
            fingerprints: vec![[0x22u8; 32], [0x33u8; 32]],
            identity_ed25519: a_id.ed25519,
        };
        let sig = alice.sign_call_sdp_v2(&base_payload).unwrap();
        assert_eq!(sig.len(), 64);
        assert!(VodozemacPqEngine::verify_call_sdp_v2(&base_payload, &sig).is_ok());

        // Ubah satu field saja -> wajib ditolak.
        macro_rules! assert_tamper_fails {
            ($mutator:expr) => {{
                let mut tampered = base_payload.clone();
                $mutator(&mut tampered);
                assert!(VodozemacPqEngine::verify_call_sdp_v2(&tampered, &sig).is_err());
            }};
        }
        assert_tamper_fails!(|p: &mut pq_layer::CallSdpV2Payload| p.sender_id = "evil".to_string());
        assert_tamper_fails!(|p: &mut pq_layer::CallSdpV2Payload| p.receiver_id = "evil".to_string());
        assert_tamper_fails!(|p: &mut pq_layer::CallSdpV2Payload| p.room_id = "room-2".to_string());
        assert_tamper_fails!(|p: &mut pq_layer::CallSdpV2Payload| p.call_id = "call-other".to_string());
        assert_tamper_fails!(|p: &mut pq_layer::CallSdpV2Payload| p.call_type = "voice".to_string());
        assert_tamper_fails!(|p: &mut pq_layer::CallSdpV2Payload| p.role = 2);
        assert_tamper_fails!(|p: &mut pq_layer::CallSdpV2Payload| p.sdp_seq = 1);
        assert_tamper_fails!(|p: &mut pq_layer::CallSdpV2Payload| p.bundle_epoch = 2);
        assert_tamper_fails!(|p: &mut pq_layer::CallSdpV2Payload| p.bundle_serial = 2);
        assert_tamper_fails!(|p: &mut pq_layer::CallSdpV2Payload| p.sdp_sha256[0] ^= 1);
        assert_tamper_fails!(|p: &mut pq_layer::CallSdpV2Payload| p.fingerprints[1][0] ^= 1);
        assert_tamper_fails!(|p: &mut pq_layer::CallSdpV2Payload| p.identity_ed25519 = b_id.ed25519);

        // Unsorted / duplicate fingerprints ditolak.
        let mut unsorted = base_payload.clone();
        unsorted.fingerprints.reverse();
        assert!(pq_layer::canonical_call_sdp_v2_bytes(&unsorted).is_err());

        // StrictSignedIdentityBundle: tolak missing device_epoch / wrong user / rollback.
        let full_bundle = alice.export_signed_bundle("dev-a", 2).unwrap();
        let identity_json = serde_json::json!({
            "user_id": full_bundle.user_id,
            "device_id": full_bundle.device_id,
            "device_epoch": full_bundle.device_epoch,
            "bundle_version": full_bundle.bundle_version,
            "serial": full_bundle.serial,
            "identity": full_bundle.identity,
            "pq_pk": full_bundle.pq_pk,
            "signature": full_bundle.signature,
        });
        let verified = crate::api::protocol_v2_api::v2_verify_signed_identity_bundle(
            identity_json.to_string(),
            "p1b-alice".to_string(),
            2,
            1,
        )
        .unwrap();
        assert_eq!(verified.device_epoch, 2);
        assert_eq!(verified.device_id, "dev-a");

        // Rollback ditolak.
        assert!(crate::api::protocol_v2_api::v2_verify_signed_identity_bundle(
            identity_json.to_string(),
            "p1b-alice".to_string(),
            3,
            1,
        )
        .is_err());

        // Missing device_epoch ditolak (tidak ada serde default).
        let mut missing_epoch = identity_json.clone();
        missing_epoch.as_object_mut().unwrap().remove("device_epoch");
        assert!(crate::api::protocol_v2_api::v2_verify_signed_identity_bundle(
            missing_epoch.to_string(),
            "p1b-alice".to_string(),
            1,
            1,
        )
        .is_err());

        // Safety Number simetris 12 grup x 5 digit.
        let sn_ab = alice.compute_safety_number_with(&b_id).unwrap();
        let sn_ba = bob.compute_safety_number_with(&a_id).unwrap();
        assert_eq!(sn_ab, sn_ba);
        let groups: Vec<&str> = sn_ab.split(' ').collect();
        assert_eq!(groups.len(), 12);
        assert!(groups
            .iter()
            .all(|g| g.len() == 5 && g.bytes().all(|c| c.is_ascii_digit())));

        let mut modified_b = b_id.clone();
        modified_b.x25519[0] ^= 0x01;
        assert_ne!(sn_ab, alice.compute_safety_number_with(&modified_b).unwrap());

        // Prekey refill batch 50 kunci Olm.
        let refill = bob.refill_prekeys("bob-dev", 50).unwrap();
        assert_eq!(refill.total_unpublished_olm_otks, 50);
        assert_eq!(refill.olm_one_time_keys.len(), 50);
        assert_eq!(refill.pq_pk.len(), 1184);

        // Daftar pesan tertunda di staging.
        let b_bundle = bob.export_signed_bundle("bob-dev", 1).unwrap();
        alice.init_outbound_session(&b_bundle, false).unwrap();
        let env = alice.encrypt_message("p1b-bob", "room-normal", b"halo").unwrap();
        bob.decrypt_envelope("staged-1b-1", "p1b-alice", &a_id, &env)
            .unwrap();
        assert_eq!(
            bob.list_pending_staged_messages().unwrap(),
            vec![crate::protocol_v2::store::dm_staging_key(
                "p1b-bob",
                "p1b-alice",
                "room-normal",
                "staged-1b-1",
            )]
        );
        bob.ack_message_persisted("p1b-alice", "room-normal", "staged-1b-1")
            .unwrap();
        assert!(bob.list_pending_staged_messages().unwrap().is_empty());

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn phase1b_mlkem768_fips203_deterministic_acvp_consistency() {
        use libcrux_ml_kem::mlkem768;

        let kg_seed = [0x42u8; 64];
        let enc_seed = [0x24u8; 32];

        let kp1 = mlkem768::generate_key_pair(kg_seed);
        let kp2 = mlkem768::generate_key_pair(kg_seed);
        assert_eq!(kp1.public_key().as_slice().len(), 1184);
        assert_eq!(kp1.private_key().as_slice().len(), 2400);
        assert_eq!(kp1.public_key().as_slice(), kp2.public_key().as_slice());
        assert_eq!(kp1.private_key().as_slice(), kp2.private_key().as_slice());

        let (ct1, ss_enc1) = mlkem768::encapsulate(kp1.public_key(), enc_seed);
        let (ct2, ss_enc2) = mlkem768::encapsulate(kp2.public_key(), enc_seed);
        assert_eq!(ct1.as_slice().len(), 1088);
        assert_eq!(ct1.as_slice(), ct2.as_slice());
        assert_eq!(ss_enc1, ss_enc2);

        let ss_dec = mlkem768::decapsulate(kp1.private_key(), &ct1);
        assert_eq!(ss_enc1, ss_dec);

        // FIPS 203 implicit rejection: ubah 1 byte ct -> tidak panic & secret berbeda deterministik.
        let mut bad_ct_arr: [u8; 1088] = *ct1.as_slice();
        bad_ct_arr[0] ^= 0x01;
        let bad_ct = mlkem768::MlKem768Ciphertext::from(bad_ct_arr);
        let ss_bad1 = mlkem768::decapsulate(kp1.private_key(), &bad_ct);
        let ss_bad2 = mlkem768::decapsulate(kp1.private_key(), &bad_ct);
        assert_eq!(ss_bad1, ss_bad2);
        assert_ne!(ss_bad1, ss_enc1);
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(64))]

        #[test]
        fn proptest_fuzz_v2_envelope_and_payload_parsers_never_panic(
            raw in prop::collection::vec(any::<u8>(), 0..=512),
        ) {
            let _ = serde_json::from_slice::<V2WireEnvelope>(&raw);
            let _ = V2PayloadEnvelope::decode_json(&raw);
            let _ = serde_json::from_slice::<GroupMessageEnvelope>(&raw);
            // Parser header v2-self tidak boleh panic untuk input acak mana pun.
            let tmp_path = temp_db_path("fuzz_self");
            let _ = std::fs::remove_file(&tmp_path);
            let store = CryptoStore::open(&tmp_path, [0x55u8; 32]).unwrap();
            let _ = open_self_message(&store, "alice", "room", &raw);
            drop(store);
            cleanup_db(&tmp_path);
        }
    }

    // ── Fase 1A: Sender Keys Grup 5-State Atomik di redb ──────────────────

    #[test]
    fn phase1a_group_sender_keys_roundtrip_out_of_order_and_replay_rejection() {
        let a_path = temp_db_path("grp_alice");
        let b_path = temp_db_path("grp_bob");
        cleanup_db(&a_path);
        cleanup_db(&b_path);

        let a_store = Arc::new(CryptoStore::open(&a_path, [0x91u8; 32]).unwrap());
        let b_store = Arc::new(CryptoStore::open(&b_path, [0x92u8; 32]).unwrap());
        let alice = GroupSenderKeyEngine::new("alice", a_store.clone());
        let bob = GroupSenderKeyEngine::new("bob", b_store.clone());
        let now = 1_766_244_000_000i64;

        let skdm = alice.ensure_our_sender_key("grp-1", now).unwrap();
        assert!(bob.register_sender_key_state(&skdm, now).unwrap());

        let mut envs = Vec::new();
        for i in 0..5 {
            let msg = format!("pesan grup #{i}");
            envs.push((
                msg.clone(),
                alice
                    .encrypt_group_message("grp-1", msg.as_bytes(), now + i)
                    .unwrap(),
            ));
        }

        // Kirim di luar urutan: [3, 1, 0, 4, 2]
        for idx in [3usize, 1, 0, 4, 2] {
            let msg_id = format!("grp-msg-{idx}");
            let pt = bob
                .decrypt_group_message(&msg_id, &envs[idx].1, now + 100)
                .unwrap();
            assert_eq!(pt, envs[idx].0.as_bytes());
            assert!(bob.ack_message_persisted("grp-1", "alice", &msg_id).unwrap());
        }

        // Replay setelah ack wajib ditolak.
        assert!(bob
            .decrypt_group_message("grp-msg-1-replay", &envs[1].1, now + 200)
            .is_err());

        // Tanda tangan dipalsukan wajib ditolak tanpa merusak ratchet untuk pesan #5.
        let (msg5, mut bad_env5) = (
            "pesan grup #5".to_string(),
            alice
                .encrypt_group_message("grp-1", b"pesan grup #5", now + 300)
                .unwrap(),
        );
        let good_sig = bad_env5.sig.clone();
        bad_env5.sig = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==".to_string();
        assert!(bob
            .decrypt_group_message("grp-msg-5-bad", &bad_env5, now + 301)
            .is_err());
        bad_env5.sig = good_sig;
        let pt5 = bob
            .decrypt_group_message("grp-msg-5", &bad_env5, now + 302)
            .unwrap();
        assert_eq!(pt5, msg5.as_bytes());
        assert!(bob
            .ack_message_persisted("grp-1", "alice", "grp-msg-5")
            .unwrap());

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn phase1a_group_two_phase_staging_crash_recovery_is_idempotent() {
        let a_path = temp_db_path("grp_crash_a");
        let b_path = temp_db_path("grp_crash_b");
        cleanup_db(&a_path);
        cleanup_db(&b_path);

        let a_store = Arc::new(CryptoStore::open(&a_path, [0x93u8; 32]).unwrap());
        let alice = GroupSenderKeyEngine::new("alice", a_store.clone());
        let now = 1_766_244_000_000i64;
        let skdm = alice.ensure_our_sender_key("grp-crash", now).unwrap();
        let env = alice
            .encrypt_group_message("grp-crash", b"penting sebelum crash", now + 1)
            .unwrap();

        {
            let b_store = Arc::new(CryptoStore::open(&b_path, [0x94u8; 32]).unwrap());
            let bob = GroupSenderKeyEngine::new("bob", b_store);
            assert!(bob.register_sender_key_state(&skdm, now).unwrap());
            let pt1 = bob
                .decrypt_group_message("grp-crash-msg-1", &env, now + 2)
                .unwrap();
            assert_eq!(pt1, b"penting sebelum crash");
            // Simulasi crash: DB ditutup sebelum ack_message_persisted() dipanggil.
        }

        {
            let b_store_reopened = Arc::new(CryptoStore::open(&b_path, [0x94u8; 32]).unwrap());
            let bob_reopened = GroupSenderKeyEngine::new("bob", b_store_reopened.clone());
            let pt2 = bob_reopened
                .decrypt_group_message("grp-crash-msg-1", &env, now + 3)
                .unwrap();
            assert_eq!(pt2, b"penting sebelum crash");
            assert!(bob_reopened
                .ack_message_persisted("grp-crash", "alice", "grp-crash-msg-1")
                .unwrap());
            assert!(!bob_reopened
                .ack_message_persisted("grp-crash", "alice", "grp-crash-msg-1")
                .unwrap());
            assert!(b_store_reopened.list_staged_keys().unwrap().is_empty());
        }

        drop(alice);
        drop(a_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn phase1a_group_max_skipped_keys_limit_and_membership_shrink_rotation() {
        let a_path = temp_db_path("grp_lim_a");
        let b_path = temp_db_path("grp_lim_b");
        cleanup_db(&a_path);
        cleanup_db(&b_path);

        let a_store = Arc::new(CryptoStore::open(&a_path, [0x95u8; 32]).unwrap());
        let b_store = Arc::new(CryptoStore::open(&b_path, [0x96u8; 32]).unwrap());
        let alice = GroupSenderKeyEngine::new("alice", a_store.clone());
        let bob = GroupSenderKeyEngine::new("bob", b_store.clone());
        let now = 1_766_244_000_000i64;

        let skdm = alice.ensure_our_sender_key("grp-lim", now).unwrap();
        assert!(bob.register_sender_key_state(&skdm, now).unwrap());
        // Anti-rollback guard: SKDM basi/duplikat ditolak.
        assert!(!bob.register_sender_key_state(&skdm, now + 1).unwrap());

        // Lompatan > MAX_SKIPPED_KEYS (1000) wajib ditolak tanpa mutasi state.
        let mut far_env = None;
        for i in 0..=(GROUP_MAX_SKIPPED_KEYS + 1) {
            far_env = Some(
                alice
                    .encrypt_group_message("grp-lim", b"skip", now + (i as i64))
                    .unwrap(),
            );
        }
        assert!(bob
            .decrypt_group_message("far-msg", far_env.as_ref().unwrap(), now + 5000)
            .is_err());
        assert_eq!(
            b_store
                .load_group_sender_state("grp-lim", "alice", 1)
                .unwrap()
                .unwrap()
                .counter,
            0
        );
        assert_eq!(
            b_store
                .count_group_skipped_keys("grp-lim", "alice", 1)
                .unwrap(),
            0
        );

        // Uji membership shrink -> otomatis rotasi key_id + tracking SKDM.
        let initial_members = vec![
            "alice".to_string(),
            "bob".to_string(),
            "charlie".to_string(),
        ];
        let sync1 = alice
            .sync_group_members("grp-lim", &initial_members, now + 6000)
            .unwrap();
        assert!(!sync1.rotated);
        assert_eq!(sync1.added_members.len(), 3);

        let after_kick = vec!["alice".to_string(), "bob".to_string()];
        let sync2 = alice
            .sync_group_members("grp-lim", &after_kick, now + 7000)
            .unwrap();
        assert!(sync2.rotated);
        assert_eq!(sync2.removed_members, vec!["charlie".to_string()]);
        let new_skdm = sync2.new_skdm.unwrap();
        assert_eq!(new_skdm.key_id, 2);

        let pending = alice
            .pending_skdm_recipients("grp-lim", 2, &after_kick)
            .unwrap();
        assert_eq!(pending, vec!["bob".to_string()]);
        alice
            .mark_skdm_distributed("grp-lim", 2, &["bob".to_string()])
            .unwrap();
        assert!(alice
            .pending_skdm_recipients("grp-lim", 2, &after_kick)
            .unwrap()
            .is_empty());

        // Uji ambang batas rotasi 5000 pesan & 30 hari.
        let mut rec = a_store.load_our_sender_key("grp-lim").unwrap().unwrap();
        assert!(!GroupSenderKeyEngine::needs_key_rotation(&rec, now + 7000));
        assert!(GroupSenderKeyEngine::needs_key_rotation(
            &rec,
            rec.created_at_ms + GROUP_ROTATION_MAX_DAYS_MS
        ));
        rec.counter = GROUP_ROTATION_MAX_MESSAGES;
        assert!(GroupSenderKeyEngine::needs_key_rotation(&rec, now + 7000));

        // clear_group menghapus seluruh state grup di 5 tabel.
        alice.clear_group("grp-lim").unwrap();
        assert!(a_store.load_our_sender_key("grp-lim").unwrap().is_none());
        assert!(a_store.load_group_members("grp-lim").unwrap().is_none());

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(16))]

        #[test]
        fn proptest_group_sender_keys_arbitrary_delivery_permutations(
            messages in prop::collection::vec(prop::collection::vec(any::<u8>(), 0..64), 1..12),
            order_keys in prop::collection::vec(any::<u32>(), 1..12),
        ) {
            let a_path = temp_db_path("pt_grp_a");
            let b_path = temp_db_path("pt_grp_b");
            cleanup_db(&a_path);
            cleanup_db(&b_path);

            let a_store = Arc::new(CryptoStore::open(&a_path, [0xA1u8; 32]).unwrap());
            let b_store = Arc::new(CryptoStore::open(&b_path, [0xA2u8; 32]).unwrap());
            let alice = GroupSenderKeyEngine::new("alice", a_store.clone());
            let bob = GroupSenderKeyEngine::new("bob", b_store.clone());
            let now = 1_766_244_000_000i64;

            let skdm = alice.ensure_our_sender_key("pt-grp", now).unwrap();
            prop_assert!(bob.register_sender_key_state(&skdm, now).unwrap());

            let mut sent = Vec::with_capacity(messages.len());
            for (i, payload) in messages.iter().enumerate() {
                let env = alice
                    .encrypt_group_message("pt-grp", payload, now + i as i64)
                    .unwrap();
                sent.push((i, payload, env));
            }

            let mut indices: Vec<usize> = (0..sent.len()).collect();
            indices.sort_by_key(|&i| order_keys[i % order_keys.len()]);

            for i in indices {
                let msg_id = format!("pt-grp-msg-{i}");
                let pt = bob
                    .decrypt_group_message(&msg_id, &sent[i].2, now + 100)
                    .unwrap();
                prop_assert_eq!(&pt, sent[i].1);
                prop_assert!(bob.ack_message_persisted("pt-grp", "alice", &msg_id).unwrap());
                // Replay wajib ditolak setelah ack.
                let dup_id = format!("{msg_id}-dup");
                prop_assert!(bob
                    .decrypt_group_message(&dup_id, &sent[i].2, now + 101)
                    .is_err());
            }

            drop(alice);
            drop(bob);
            drop(a_store);
            drop(b_store);
            cleanup_db(&a_path);
            cleanup_db(&b_path);
        }
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(16))]

        #[test]
        fn proptest_mkst_v2_arbitrary_lengths_preserve_16kb_bucket_and_roundtrip(
            data in prop::collection::vec(any::<u8>(), 0..=200_000),
            key in any::<[u8; 32]>(),
        ) {
            let in_path = temp_media_path("pt_in");
            let ct_path = temp_media_path("pt_ct");
            let out_path = temp_media_path("pt_out");

            std::fs::write(&in_path, &data).unwrap();
            let enc = encrypt_file_mkst_v2(&in_path, &ct_path, &key).unwrap();
            prop_assert_eq!(enc.orig_size, data.len() as u64);
            prop_assert_eq!(enc.padded_plaintext_size % (MKST_V2_PADDING_BLOCK as u64), 0);
            prop_assert!(enc.padded_plaintext_size >= MKST_V2_PADDING_BLOCK as u64);
            prop_assert_eq!(
                enc.padded_plaintext_size,
                expected_padded_plaintext_size(data.len() as u64)
            );

            let dec_len = decrypt_file_mkst_v2(&ct_path, &out_path, &key, &enc.ciphertext_hash)
                .unwrap();
            prop_assert_eq!(dec_len, data.len() as u64);
            let recovered = std::fs::read(&out_path).unwrap();
            prop_assert_eq!(recovered, data);

            cleanup_db(&in_path);
            cleanup_db(&ct_path);
            cleanup_db(&out_path);
        }
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(32))]

        #[test]
        fn proptest_dual_room_messages_and_staging_retries(
            ops in prop::collection::vec((any::<bool>(), any::<bool>(), prop::collection::vec(any::<u8>(), 0..64)), 1..12)
        ) {
            let (a_path, a_store, alice) = new_peer("p-alice", 0x61);
            let (b_path, b_store, bob) = new_peer("p-bob", 0x62);
            let a_id = alice.local_identity().unwrap();
            let b_id = bob.local_identity().unwrap();
            let b_bundle = bob.export_signed_bundle("b-dev", 1).unwrap();
            alice.init_outbound_session(&b_bundle, false).unwrap();

            for (idx, (from_alice, use_guardian, payload)) in ops.into_iter().enumerate() {
                let room = if use_guardian { "room-guardian" } else { "room-normal" };
                let msg_id = format!("pt-msg-{idx}");
                if from_alice {
                    let env = alice.encrypt_message("p-bob", room, &payload).unwrap();
                    let p1 = bob.decrypt_envelope(&msg_id, "p-alice", &a_id, &env).unwrap();
                    // Duplikasi panggilan sebelum ack harus tetap idempoten.
                    let p2 = bob.decrypt_envelope(&msg_id, "p-alice", &a_id, &env).unwrap();
                    prop_assert_eq!(&p1, &payload);
                    prop_assert_eq!(&p2, &payload);
                    prop_assert!(bob.ack_message_persisted("p-alice", room, &msg_id).unwrap());
                } else if idx > 0 {
                    // Bob baru boleh mengirim setelah menerima pesan pertama Alice.
                    if bob.load_peer_session("p-alice").unwrap().is_some() {
                        let env = bob.encrypt_message("p-alice", room, &payload).unwrap();
                        let p1 = alice.decrypt_envelope(&msg_id, "p-bob", &b_id, &env).unwrap();
                        prop_assert_eq!(&p1, &payload);
                        prop_assert!(alice.ack_message_persisted("p-bob", room, &msg_id).unwrap());
                    }
                }
            }

            drop(alice);
            drop(bob);
            drop(a_store);
            drop(b_store);
            cleanup_db(&a_path);
            cleanup_db(&b_path);
        }

        #[test]
        fn proptest_tampered_header_or_ciphertext_always_rejected(
            key in any::<[u8; 32]>(),
            body in prop::collection::vec(any::<u8>(), 1..128),
            tamper_kind in 0u8..4u8,
            byte_idx in any::<usize>(),
        ) {
            let header = V2EnvelopeHeader {
                v: 2,
                sender_id: "alice".to_string(),
                room_id: "room-normal".to_string(),
                pq_epoch: 1,
                pq_ct: None,
                pq_ephemeral_pk: None,
                pq_ephemeral_sig: None,
                pq_ack_epoch: None,
                olm_is_prekey: false,
            };
            let mut env = seal_outer(&key, header, &body).unwrap();
            match tamper_kind {
                0 => env.header.room_id = "room-guardian".to_string(),
                1 => env.header.sender_id = "mallory".to_string(),
                2 => env.header.pq_epoch = 2,
                _ => {
                    let i = byte_idx % env.ciphertext.len();
                    env.ciphertext[i] ^= 0x01;
                }
            }
            prop_assert!(open_outer(&key, &env).is_err());
        }
    }

    // ── Gelombang 1 Audit Protokol v2 (F-1, F-2, F-8, Blind Spot #1) ──────

    #[test]
    fn test_f1_bundle_verifies_any_claimed_otk_from_pool_50() {
        let (a_path, a_store, alice) = new_peer("alice-f1", 0x61);
        let (b_path, b_store, bob) = new_peer("bob-f1", 0x62);
        let b_id = bob.local_identity().unwrap();

        let refill = bob.refill_prekeys("bob-dev-1", 50).unwrap();
        assert_eq!(refill.olm_one_time_keys.len(), 50);

        let base_bundle = bob.export_signed_bundle("bob-dev-1", 1).unwrap();

        // Simulasikan claim acak OTK ke-1, ke-25, dan ke-50 dari pool SQL:
        // semua wajib lolos verify_bundle, init_outbound_session, & encrypt/decrypt.
        for idx in [0usize, 24, 49] {
            let claimed = &refill.olm_one_time_keys[idx];
            let mut bundle = base_bundle.clone();
            bundle.olm_otk_key_id = claimed.key_id.clone();
            bundle.olm_otk = claimed.public_key;
            bundle.olm_otk_signature = claimed.signature.clone();

            bundle.verify_bundle(1, 0).expect("OTK pool harus valid");
            alice
                .init_outbound_session(&bundle, true)
                .expect("init_outbound_session harus berhasil untuk setiap OTK pool");

            let env = alice
                .encrypt_message("bob-f1", "room-f1", format!("halo-{idx}").as_bytes())
                .unwrap();
            let a_id = alice.local_identity().unwrap();
            let pt = bob
                .decrypt_envelope(&format!("msg-f1-{idx}"), "alice-f1", &a_id, &env)
                .unwrap();
            assert_eq!(pt, format!("halo-{idx}").as_bytes());
            alice.reset_peer_session("bob-f1").unwrap();
            bob.reset_peer_session("alice-f1").unwrap();
        }

        // Pastikan identitas Bob tetap cocok pada sesi terakhir.
        alice.init_outbound_session(&base_bundle, false).unwrap();
        assert_eq!(
            alice.load_peer_session("bob-f1").unwrap().unwrap().peer_identity,
            b_id
        );

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_f1_tampered_otk_signature_rejected() {
        let (b_path, b_store, bob) = new_peer("bob-f1-tamper", 0x63);
        let refill = bob.refill_prekeys("bob-dev-1", 5).unwrap();
        let mut bundle = bob.export_signed_bundle("bob-dev-1", 1).unwrap();

        let claimed = &refill.olm_one_time_keys[0];
        bundle.olm_otk_key_id = claimed.key_id.clone();
        bundle.olm_otk = claimed.public_key;
        bundle.olm_otk_signature = claimed.signature.clone();
        assert!(bundle.verify_bundle(1, 0).is_ok());

        let mut bad_sig = bundle.clone();
        bad_sig.olm_otk_signature[0] ^= 0x01;
        assert!(bad_sig.verify_bundle(1, 0).is_err());

        let mut bad_otk = bundle.clone();
        bad_otk.olm_otk[0] ^= 0xFF;
        assert!(bad_otk.verify_bundle(1, 0).is_err());

        drop(bob);
        drop(b_store);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_f2_mark_prekeys_published_allows_fresh_unique_refill() {
        let (b_path, b_store, bob) = new_peer("bob-f2", 0x64);

        let batch1 = bob.refill_prekeys("bob-dev-1", 10).unwrap();
        let ids1: std::collections::HashSet<String> = batch1
            .olm_one_time_keys
            .iter()
            .map(|k| k.key_id.clone())
            .collect();
        assert_eq!(ids1.len(), 10);

        bob.mark_prekeys_published().unwrap();

        let batch2 = bob.refill_prekeys("bob-dev-1", 10).unwrap();
        let ids2: std::collections::HashSet<String> = batch2
            .olm_one_time_keys
            .iter()
            .map(|k| k.key_id.clone())
            .collect();
        assert_eq!(ids2.len(), 10);
        assert!(ids1.is_disjoint(&ids2), "Batch refill kedua wajib punya key_id baru");

        drop(bob);
        drop(b_store);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_blindspot1_epoch_bump_allows_serial_reset_and_blocks_rollback() {
        let (a_path, a_store, alice) = new_peer("alice-ep", 0x65);
        let (b1_path, b1_store, bob_dev1) = new_peer("bob-ep", 0x66);
        let (b2_path, b2_store, bob_dev2) = new_peer("bob-ep", 0x67);

        // Naikkan serial perangkat 1 hingga >= 5
        let mut b1_bundle = bob_dev1.export_signed_bundle("dev-1", 1).unwrap();
        for _ in 0..4 {
            b1_bundle = bob_dev1.export_signed_bundle("dev-1", 1).unwrap();
        }
        assert!(b1_bundle.serial >= 5);
        let changed1 = alice.init_outbound_session(&b1_bundle, false).unwrap();
        assert!(!changed1);

        // Rollback pada epoch yang sama (serial=1 < 5) wajib ditolak
        let mut stale_same_epoch = b1_bundle.clone();
        stale_same_epoch.serial = 1;
        assert!(alice.init_outbound_session(&stale_same_epoch, false).is_err());

        // Perangkat baru (epoch=2) dengan serial=1: ditolak bila allow_identity_change=false,
        // diterima & lapor identity_changed=true bila allow_identity_change=true.
        let b2_bundle = bob_dev2.export_signed_bundle("dev-2", 2).unwrap();
        assert_eq!(b2_bundle.device_epoch, 2);
        assert_eq!(b2_bundle.serial, 1);
        let freeze_err = alice.init_outbound_session(&b2_bundle, false).unwrap_err();
        assert!(freeze_err.contains("PEER_IDENTITY_CHANGED"));
        let changed2 = alice.init_outbound_session(&b2_bundle, true).unwrap();
        assert!(changed2, "Ganti perangkat baru wajib menandai identity_changed=true");

        // Rollback ke epoch=1 serial tinggi (99) wajib ditolak setelah sesi berada di epoch=2
        let mut stale_old_epoch = b1_bundle.clone();
        stale_old_epoch.serial = 99;
        assert!(alice.init_outbound_session(&stale_old_epoch, true).is_err());

        drop(alice);
        drop(bob_dev1);
        drop(bob_dev2);
        drop(a_store);
        drop(b1_store);
        drop(b2_store);
        cleanup_db(&a_path);
        cleanup_db(&b1_path);
        cleanup_db(&b2_path);
    }

    #[test]
    fn test_120_claims_exhaust_pool_refill_and_fallback_last_resort() {
        let (b_path, b_store, bob) = new_peer("bob-120", 0x70);
        let b_id = bob.local_identity().unwrap();

        let batch1 = bob.refill_prekeys("dev-bob", 50).unwrap();
        assert_eq!(batch1.olm_one_time_keys.len(), 50);
        let ids1: std::collections::HashSet<String> = batch1
            .olm_one_time_keys
            .iter()
            .map(|k| k.key_id.clone())
            .collect();
        assert_eq!(ids1.len(), 50);
        bob.mark_prekeys_published().unwrap();

        let base_bundle = bob.export_signed_bundle("dev-bob", 1).unwrap();

        // 1. Klaim 1..50 memakai pool OTK reguler.
        for i in 0..50usize {
            let sender_id = format!("alice-r1-{i}");
            let (a_path, a_store, alice) = new_peer(&sender_id, (i as u8).wrapping_add(1));
            let a_id = alice.local_identity().unwrap();
            let otk = &batch1.olm_one_time_keys[i];
            let mut bundle = base_bundle.clone();
            bundle.olm_otk_key_id = otk.key_id.clone();
            bundle.olm_otk = otk.public_key;
            bundle.olm_otk_signature = otk.signature.clone();
            bundle.olm_otk_is_fallback = false;

            bundle.verify_bundle(1, 0).expect("OTK reguler valid");
            alice.init_outbound_session(&bundle, false).unwrap();
            let env = alice
                .encrypt_message("bob-120", "room-120", format!("otk-{i}").as_bytes())
                .unwrap();
            let pt = bob
                .decrypt_envelope(&format!("m-otk-{i}"), &sender_id, &a_id, &env)
                .unwrap();
            assert_eq!(pt, format!("otk-{i}").as_bytes());
            assert!(bob
                .ack_message_persisted(&sender_id, "room-120", &format!("m-otk-{i}"))
                .unwrap());

            drop(alice);
            drop(a_store);
            cleanup_db(&a_path);
        }

        // 2. Klaim 51..70 (20 pengirim saat OTK habis) memakai *last-resort* fallback key.
        for i in 0..20usize {
            let sender_id = format!("alice-fb-{i}");
            let (a_path, a_store, alice) = new_peer(&sender_id, (i as u8).wrapping_add(101));
            let a_id = alice.local_identity().unwrap();
            let fb = &batch1.olm_fallback_key;
            let mut bundle = base_bundle.clone();
            bundle.olm_otk_key_id = fb.key_id.clone();
            bundle.olm_otk = fb.public_key;
            bundle.olm_otk_signature = fb.signature.clone();
            bundle.olm_otk_is_fallback = true;

            bundle.verify_bundle(1, 0).expect("Fallback key valid");
            alice.init_outbound_session(&bundle, false).unwrap();
            let env = alice
                .encrypt_message("bob-120", "room-120", format!("fb-{i}").as_bytes())
                .unwrap();
            let pt = bob
                .decrypt_envelope(&format!("m-fb-{i}"), &sender_id, &a_id, &env)
                .unwrap();
            assert_eq!(pt, format!("fb-{i}").as_bytes());
            assert!(bob
                .ack_message_persisted(&sender_id, "room-120", &format!("m-fb-{i}"))
                .unwrap());

            // Bob membalas pengirim fallback untuk memastikan sesi dua arah penuh.
            let reply_env = bob
                .encrypt_message(&sender_id, "room-120", format!("re-fb-{i}").as_bytes())
                .unwrap();
            let reply_pt = alice
                .decrypt_envelope(&format!("r-fb-{i}"), "bob-120", &b_id, &reply_env)
                .unwrap();
            assert_eq!(reply_pt, format!("re-fb-{i}").as_bytes());

            drop(alice);
            drop(a_store);
            cleanup_db(&a_path);
        }

        // 3. Refill 50 OTK baru: seluruh key_id wajib unik terhadap batch 1.
        let batch2 = bob.refill_prekeys("dev-bob", 50).unwrap();
        assert_eq!(batch2.olm_one_time_keys.len(), 50);
        let ids2: std::collections::HashSet<String> = batch2
            .olm_one_time_keys
            .iter()
            .map(|k| k.key_id.clone())
            .collect();
        assert_eq!(ids2.len(), 50);
        assert!(ids1.is_disjoint(&ids2), "Batch 2 wajib punya key_id unik");
        bob.mark_prekeys_published().unwrap();

        // 4. Klaim 71..120 memakai 50 OTK baru hasil refill.
        for i in 0..50usize {
            let sender_id = format!("alice-r2-{i}");
            let (a_path, a_store, alice) = new_peer(&sender_id, (i as u8).wrapping_add(151));
            let a_id = alice.local_identity().unwrap();
            let otk = &batch2.olm_one_time_keys[i];
            let mut bundle = base_bundle.clone();
            bundle.olm_otk_key_id = otk.key_id.clone();
            bundle.olm_otk = otk.public_key;
            bundle.olm_otk_signature = otk.signature.clone();
            bundle.olm_otk_is_fallback = false;

            bundle.verify_bundle(1, 0).expect("OTK refill valid");
            alice.init_outbound_session(&bundle, false).unwrap();
            let env = alice
                .encrypt_message("bob-120", "room-120", format!("r2-{i}").as_bytes())
                .unwrap();
            let pt = bob
                .decrypt_envelope(&format!("m-r2-{i}"), &sender_id, &a_id, &env)
                .unwrap();
            assert_eq!(pt, format!("r2-{i}").as_bytes());

            drop(alice);
            drop(a_store);
            cleanup_db(&a_path);
        }

        drop(bob);
        drop(b_store);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_interleaving_glare_refill_epoch_change_and_identity_freeze() {
        // (a) Glare dua arah + pesan PreKey tiba out-of-order.
        let (a_path, a_store, alice) = new_peer("il-alice", 0x81);
        let (b_path, b_store, bob) = new_peer("il-bob", 0x82);
        let a_id = alice.local_identity().unwrap();
        let b_id = bob.local_identity().unwrap();

        let b_refill = bob.refill_prekeys("bob-dev-1", 5).unwrap();
        let a_bundle = alice.export_signed_bundle("alice-dev-1", 1).unwrap();
        let b_bundle = bob.export_signed_bundle("bob-dev-1", 1).unwrap();
        bob.mark_prekeys_published().unwrap();

        alice.init_outbound_session(&b_bundle, false).unwrap();
        bob.init_outbound_session(&a_bundle, false).unwrap();

        let a1 = alice.encrypt_message("il-bob", "room-il", b"a1").unwrap();
        let a2 = alice.encrypt_message("il-bob", "room-il", b"a2").unwrap();
        let b1 = bob.encrypt_message("il-alice", "room-il", b"b1").unwrap();
        let b2 = bob.encrypt_message("il-alice", "room-il", b"b2").unwrap();

        assert_eq!(bob.decrypt_envelope("il-a2", "il-alice", &a_id, &a2).unwrap(), b"a2");
        assert_eq!(bob.decrypt_envelope("il-a1", "il-alice", &a_id, &a1).unwrap(), b"a1");
        assert_eq!(alice.decrypt_envelope("il-b2", "il-bob", &b_id, &b2).unwrap(), b"b2");
        assert_eq!(alice.decrypt_envelope("il-b1", "il-bob", &b_id, &b1).unwrap(), b"b1");

        // Konvergensi sesudah glare out-of-order.
        let a3 = alice.encrypt_message("il-bob", "room-il", b"a3-after").unwrap();
        assert_eq!(bob.decrypt_envelope("il-a3", "il-alice", &a_id, &a3).unwrap(), b"a3-after");
        let b3 = bob.encrypt_message("il-alice", "room-il", b"b3-after").unwrap();
        assert_eq!(alice.decrypt_envelope("il-b3", "il-bob", &b_id, &b3).unwrap(), b"b3-after");

        // (b) Refill + rotasi fallback key saat pesan PreKey Charlie (OTK) & Dave (fallback lama) in-flight.
        let (c_path, c_store, charlie) = new_peer("il-charlie", 0x83);
        let (d_path, d_store, dave) = new_peer("il-dave", 0x84);
        let c_id = charlie.local_identity().unwrap();
        let d_id = dave.local_identity().unwrap();

        let c_otk = b_refill
            .olm_one_time_keys
            .iter()
            .find(|k| k.key_id != b_bundle.olm_otk_key_id)
            .expect("Harus ada OTK unik selain milik Alice");
        let mut c_bundle = b_bundle.clone();
        c_bundle.olm_otk_key_id = c_otk.key_id.clone();
        c_bundle.olm_otk = c_otk.public_key;
        c_bundle.olm_otk_signature = c_otk.signature.clone();
        charlie.init_outbound_session(&c_bundle, false).unwrap();
        let c_msg = charlie.encrypt_message("il-bob", "room-c", b"charlie-inflight").unwrap();

        let mut d_bundle = b_bundle.clone();
        d_bundle.olm_otk_key_id = b_refill.olm_fallback_key.key_id.clone();
        d_bundle.olm_otk = b_refill.olm_fallback_key.public_key;
        d_bundle.olm_otk_signature = b_refill.olm_fallback_key.signature.clone();
        d_bundle.olm_otk_is_fallback = true;
        dave.init_outbound_session(&d_bundle, false).unwrap();
        let d_msg = dave.encrypt_message("il-bob", "room-d", b"dave-inflight").unwrap();

        // Bob refill + rotasi fallback sebelum pesan Charlie & Dave mendarat.
        let _ = bob.refill_prekeys("bob-dev-1", 10).unwrap();
        let _ = bob.rotate_fallback_key("bob-dev-1").unwrap();
        bob.mark_prekeys_published().unwrap();

        assert_eq!(
            bob.decrypt_envelope("il-c1", "il-charlie", &c_id, &c_msg).unwrap(),
            b"charlie-inflight"
        );
        assert_eq!(
            bob.decrypt_envelope("il-d1", "il-dave", &d_id, &d_msg).unwrap(),
            b"dave-inflight"
        );

        // (c) Ganti perangkat (epoch naik) -> ditolak bila allow_identity_change=false dan sesi lama utuh.
        let (b2_path, b2_store, bob_new) = new_peer("il-bob", 0x85);
        let b2_bundle = bob_new.export_signed_bundle("bob-dev-2", 2).unwrap();
        let err = alice.init_outbound_session(&b2_bundle, false).unwrap_err();
        assert!(err.contains("PEER_IDENTITY_CHANGED"));
        assert_eq!(
            alice.load_peer_session("il-bob").unwrap().unwrap().peer_identity,
            b_id,
            "Sesi lama tidak boleh tertimpa saat frozen"
        );
        assert!(alice.init_outbound_session(&b2_bundle, true).unwrap());
        let b2_id = bob_new.local_identity().unwrap();
        let env_after_accept = alice.encrypt_message("il-bob", "room-il", b"new-dev").unwrap();
        assert_eq!(
            bob_new.decrypt_envelope("il-after-accept", "il-alice", &a_id, &env_after_accept).unwrap(),
            b"new-dev"
        );
        assert_eq!(
            alice.load_peer_session("il-bob").unwrap().unwrap().peer_identity,
            b2_id
        );

        drop(alice);
        drop(bob);
        drop(bob_new);
        drop(charlie);
        drop(dave);
        drop(a_store);
        drop(b_store);
        drop(b2_store);
        drop(c_store);
        drop(d_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
        cleanup_db(&b2_path);
        cleanup_db(&c_path);
        cleanup_db(&d_path);
    }

    #[test]
    fn test_fallback_domain_separation_and_auto_rotation_lifecycle() {
        let (b_path, b_store, bob) = new_peer("fb-dom-bob", 0x91);
        let (a1_path, a1_store, alice1) = new_peer("fb-dom-a1", 0x92);
        let (a2_path, a2_store, alice2) = new_peer("fb-dom-a2", 0x93);
        let a1_id = alice1.local_identity().unwrap();
        let a2_id = alice2.local_identity().unwrap();

        let batch1 = bob.refill_prekeys("bob-dev", 5).unwrap();
        let base_bundle = bob.export_signed_bundle("bob-dev", 1).unwrap();
        bob.mark_prekeys_published().unwrap();
        assert!(!bob.needs_fallback_rotation().unwrap());

        // 1. Domain separation: menukar flag olm_otk_is_fallback wajib gagal verify_bundle.
        let mut reg_as_fb = base_bundle.clone();
        reg_as_fb.olm_otk_key_id = batch1.olm_one_time_keys[0].key_id.clone();
        reg_as_fb.olm_otk = batch1.olm_one_time_keys[0].public_key;
        reg_as_fb.olm_otk_signature = batch1.olm_one_time_keys[0].signature.clone();
        reg_as_fb.olm_otk_is_fallback = true;
        assert!(reg_as_fb.verify_bundle(1, 0).is_err());

        let mut fb_as_reg = base_bundle.clone();
        fb_as_reg.olm_otk_key_id = batch1.olm_fallback_key.key_id.clone();
        fb_as_reg.olm_otk = batch1.olm_fallback_key.public_key;
        fb_as_reg.olm_otk_signature = batch1.olm_fallback_key.signature.clone();
        fb_as_reg.olm_otk_is_fallback = false;
        assert!(fb_as_reg.verify_bundle(1, 0).is_err());

        // Bundle fallback sah lolos verifikasi.
        let mut fb_valid = fb_as_reg.clone();
        fb_valid.olm_otk_is_fallback = true;
        assert!(fb_valid.verify_bundle(1, 0).is_ok());

        // 2. Alice1 & Alice2 memakai fallback key lama; pesan Alice2 masih in-flight.
        alice1.init_outbound_session(&fb_valid, false).unwrap();
        let m1 = alice1
            .encrypt_message("fb-dom-bob", "r1", b"from-alice1-fb")
            .unwrap();
        alice2.init_outbound_session(&fb_valid, false).unwrap();
        let m2_inflight = alice2
            .encrypt_message("fb-dom-bob", "r2", b"from-alice2-fb-inflight")
            .unwrap();

        // Bob mendekripsi pesan Alice1 -> needs_fallback_rotation otomatis true.
        assert_eq!(
            bob.decrypt_envelope("m1-fb", "fb-dom-a1", &a1_id, &m1)
                .unwrap(),
            b"from-alice1-fb"
        );
        assert!(bob.needs_fallback_rotation().unwrap());

        // Rotasi otomatis di refill_prekeys -> key_id & pubkey baru, lalu publish sukses.
        let batch2 = bob.refill_prekeys("bob-dev", 5).unwrap();
        assert_ne!(batch2.olm_fallback_key.key_id, batch1.olm_fallback_key.key_id);
        assert_ne!(
            batch2.olm_fallback_key.public_key,
            batch1.olm_fallback_key.public_key
        );
        // Panggilan rotate_fallback_key kedua sebelum publish tidak menggeser fallback unpublished.
        let retry_fb = bob.rotate_fallback_key("bob-dev").unwrap();
        assert_eq!(retry_fb.key_id, batch2.olm_fallback_key.key_id);

        bob.mark_prekeys_published().unwrap();
        assert!(!bob.needs_fallback_rotation().unwrap());

        // Pesan in-flight Alice2 yang masih memakai fallback lama tetap terdekripsi!
        assert_eq!(
            bob.decrypt_envelope("m2-fb", "fb-dom-a2", &a2_id, &m2_inflight)
                .unwrap(),
            b"from-alice2-fb-inflight"
        );

        drop(bob);
        drop(alice1);
        drop(alice2);
        drop(b_store);
        drop(a1_store);
        drop(a2_store);
        cleanup_db(&b_path);
        cleanup_db(&a1_path);
        cleanup_db(&a2_path);
    }

    #[test]
    fn test_verified_peer_inbound_message_from_new_identity_rejected_until_reset() {
        let (a_path, a_store, alice) = new_peer("inb-alice", 0x94);
        let (b1_path, b1_store, bob_old) = new_peer("inb-bob", 0x95);
        let (b2_path, b2_store, bob_new) = new_peer("inb-bob", 0x96);
        let b1_id = bob_old.local_identity().unwrap();
        let b2_id = bob_new.local_identity().unwrap();

        // Sesi awal aktif antara Alice dan Bob perangkat lama.
        let b1_bundle = bob_old.export_signed_bundle("bob-d1", 1).unwrap();
        alice.init_outbound_session(&b1_bundle, false).unwrap();
        let a_bundle = alice.export_signed_bundle("alice-d1", 1).unwrap();

        // Bob ganti perangkat baru & mengirim PreKey masuk lebih dulu ke Alice.
        bob_new.init_outbound_session(&a_bundle, false).unwrap();
        let inbound_new = bob_new
            .encrypt_message("inb-alice", "room-inb", b"halo-dari-perangkat-baru")
            .unwrap();

        // Alice wajib menolak dekripsi dengan PEER_IDENTITY_CHANGED tanpa menimpa sesi lama.
        let err = alice
            .decrypt_envelope("inb-m1", "inb-bob", &b2_id, &inbound_new)
            .unwrap_err();
        assert!(err.contains("PEER_IDENTITY_CHANGED"));
        assert_eq!(
            alice.load_peer_session("inb-bob").unwrap().unwrap().peer_identity,
            b1_id
        );

        // Setelah pengguna menyetujui perubahan kunci -> reset_peer_session (3A).
        assert!(alice.reset_peer_session("inb-bob").unwrap());
        assert!(alice.load_peer_session("inb-bob").unwrap().is_none());

        // Kiriman PreKey perangkat baru Bob kini langsung berhasil didekripsi Alice.
        assert_eq!(
            alice
                .decrypt_envelope("inb-m1", "inb-bob", &b2_id, &inbound_new)
                .unwrap(),
            b"halo-dari-perangkat-baru"
        );
        assert_eq!(
            alice.load_peer_session("inb-bob").unwrap().unwrap().peer_identity,
            b2_id
        );

        drop(alice);
        drop(bob_old);
        drop(bob_new);
        drop(a_store);
        drop(b1_store);
        drop(b2_store);
        cleanup_db(&a_path);
        cleanup_db(&b1_path);
        cleanup_db(&b2_path);
    }

    #[test]
    fn test_f7_epoch1_ack_stops_repeated_pq_ct_across_50_messages() {
        let t0 = 1_700_000_000_000i64;
        let (a_path, a_store, alice) = new_peer("f7-alice", 0x61);
        let (b_path, b_store, bob) = new_peer("f7-bob", 0x62);
        let a_id = alice.local_identity().unwrap();
        let b_id = bob.local_identity().unwrap();
        let b_bundle = bob.export_signed_bundle("b-dev-1", 1).unwrap();
        alice.init_outbound_session(&b_bundle, false).unwrap();

        let m0 = alice.encrypt_message_at("f7-bob", "r1", b"hello-ep1", t0).unwrap();
        assert_eq!(m0.header.pq_epoch, 1);
        assert!(m0.header.pq_ct.is_some());
        assert_eq!(m0.header.pq_ack_epoch, None);
        assert_eq!(bob.decrypt_envelope_at("f7-m0", "f7-alice", &a_id, &m0, t0).unwrap(), b"hello-ep1");

        // Balasan pertama penerima epoch 1 wajib membawa pq_ack_epoch = Some(1).
        let b_reply = bob.encrypt_message_at("f7-alice", "r1", b"reply-ep1", t0).unwrap();
        assert_eq!(b_reply.header.pq_epoch, 1);
        assert_eq!(b_reply.header.pq_ack_epoch, Some(1));
        assert_eq!(alice.decrypt_envelope_at("f7-b0", "f7-bob", &b_id, &b_reply, t0).unwrap(), b"reply-ep1");

        // 50 pesan penginisiasi berikutnya harus tanpa pq_ct berulang.
        for i in 0..50 {
            let env = alice
                .encrypt_message_at("f7-bob", "r1", format!("msg-{i}").as_bytes(), t0 + i)
                .unwrap();
            assert_eq!(env.header.pq_epoch, 1);
            assert!(env.header.pq_ct.is_none(), "pq_ct masih terkirim pada pesan #{i}");
            assert_eq!(
                bob.decrypt_envelope_at(&format!("f7-a-{i}"), "f7-alice", &a_id, &env, t0 + i).unwrap(),
                format!("msg-{i}").as_bytes()
            );
        }

        // Ack tidak dikirim berulang tanpa sebab oleh Bob.
        let b_reply_2 = bob.encrypt_message_at("f7-alice", "r1", b"reply-2", t0 + 100).unwrap();
        assert_eq!(b_reply_2.header.pq_ack_epoch, None);

        // Bila lawan kembali mengirim pq_ct epoch kini, ack di-arm ulang tepat untuk 1 pesan keluar.
        let mut a_sess = alice.load_peer_session("f7-bob").unwrap().unwrap();
        a_sess.pq_state.outbound_pq_ct = m0.header.pq_ct.clone();
        a_store.save_session("f7-bob", &a_sess).unwrap();
        let valid_with_ct = alice.encrypt_message_at("f7-bob", "r1", b"resend-ct", t0 + 103).unwrap();
        assert!(valid_with_ct.header.pq_ct.is_some());
        assert_eq!(
            bob.decrypt_envelope_at("f7-valid-ct", "f7-alice", &a_id, &valid_with_ct, t0 + 103).unwrap(),
            b"resend-ct"
        );
        let bob_rearm = bob.load_peer_session("f7-alice").unwrap().unwrap();
        assert_eq!(bob_rearm.pq_state.ack_epoch_to_send, Some(1));
        let b_reack = bob.encrypt_message_at("f7-alice", "r1", b"reack", t0 + 104).unwrap();
        assert_eq!(b_reack.header.pq_ack_epoch, Some(1));
        let b_after_reack = bob.encrypt_message_at("f7-alice", "r1", b"no-reack", t0 + 105).unwrap();
        assert_eq!(b_after_reack.header.pq_ack_epoch, None);

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_f6_previous_epoch_expires_after_32_current_messages() {
        let t0 = 1_700_000_000_000i64;
        let (a_path, a_store, alice) = new_peer("f6-32-a", 0x63);
        let (b_path, b_store, bob) = new_peer("f6-32-b", 0x64);
        let a_id = alice.local_identity().unwrap();
        let b_id = bob.local_identity().unwrap();
        let b_bundle = bob.export_signed_bundle("b-dev-1", 1).unwrap();
        alice.init_outbound_session(&b_bundle, false).unwrap();

        let init = alice.encrypt_message_at("f6-32-b", "r1", b"init", t0).unwrap();
        assert_eq!(bob.decrypt_envelope_at("32-init", "f6-32-a", &a_id, &init, t0).unwrap(), b"init");

        // Bob menyimpan 2 pesan epoch 1 tertunda untuk Alice.
        let bob_old_ok = bob.encrypt_message_at("f6-32-a", "r1", b"old-ok", t0 + 1).unwrap();
        let bob_old_late = bob.encrypt_message_at("f6-32-a", "r1", b"old-late", t0 + 2).unwrap();
        assert_eq!(bob_old_ok.header.pq_epoch, 1);

        // Alice tawarkan rekey epoch 2 -> Bob mempromosikan & membalas epoch 2.
        alice.initiate_pq_rekey("f6-32-b").unwrap();
        let offer = alice.encrypt_message_at("f6-32-b", "r1", b"offer-ep2", t0 + 3).unwrap();
        bob.decrypt_envelope_at("32-offer", "f6-32-a", &a_id, &offer, t0 + 3).unwrap();

        // Pesan promosi di Alice = pesan epoch kini ke-1 (sisa 31).
        let promo = bob.encrypt_message_at("f6-32-a", "r1", b"promo-1", t0 + 4).unwrap();
        assert_eq!(promo.header.pq_epoch, 2);
        alice.decrypt_envelope_at("32-promo-1", "f6-32-b", &b_id, &promo, t0 + 4).unwrap();
        assert_eq!(
            alice.load_peer_session("f6-32-b").unwrap().unwrap().pq_state.previous_epoch_current_messages_remaining,
            31
        );

        // Pesan ke-2..ke-31 (30 pesan lagi) -> total 31 pesan epoch kini.
        for i in 2..=31 {
            let env = bob.encrypt_message_at("f6-32-a", "r1", format!("ep2-{i}").as_bytes(), t0 + 4 + i).unwrap();
            alice.decrypt_envelope_at(&format!("32-ep2-{i}"), "f6-32-b", &b_id, &env, t0 + 4 + i).unwrap();
        }
        assert_eq!(
            alice.load_peer_session("f6-32-b").unwrap().unwrap().pq_state.previous_epoch_current_messages_remaining,
            1
        );

        // Pesan epoch lama yang tiba sesudah 31 pesan epoch kini masih terbaca & tidak mengurangi sisa.
        assert_eq!(
            alice.decrypt_envelope_at("32-old-ok", "f6-32-b", &b_id, &bob_old_ok, t0 + 50).unwrap(),
            b"old-ok"
        );
        assert_eq!(
            alice.load_peer_session("f6-32-b").unwrap().unwrap().pq_state.previous_epoch_current_messages_remaining,
            1
        );

        // Pesan epoch kini ke-32 menutup jendela previous_epoch.
        let ep2_32 = bob.encrypt_message_at("f6-32-a", "r1", b"ep2-32", t0 + 51).unwrap();
        alice.decrypt_envelope_at("32-ep2-32", "f6-32-b", &b_id, &ep2_32, t0 + 51).unwrap();
        let a_pq = alice.load_peer_session("f6-32-b").unwrap().unwrap().pq_state;
        assert_eq!(a_pq.previous_epoch, None);
        assert_eq!(a_pq.previous_key, None);
        assert_eq!(a_pq.previous_epoch_current_messages_remaining, 0);

        // Pesan epoch lama sesudah jendela habis gagal jujur.
        assert!(alice.decrypt_envelope_at("32-old-late", "f6-32-b", &b_id, &bob_old_late, t0 + 52).is_err());

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_f6_previous_epoch_expires_at_7_day_deadline_with_injected_clock() {
        let t0 = 1_700_000_000_000i64;
        let ttl = crate::protocol_v2::pq_layer::PQ_PREVIOUS_EPOCH_TTL_MS;
        let (a_path, a_store, alice) = new_peer("f6-ttl-a", 0x65);
        let (b_path, b_store, bob) = new_peer("f6-ttl-b", 0x66);
        let a_id = alice.local_identity().unwrap();
        let b_id = bob.local_identity().unwrap();
        let b_bundle = bob.export_signed_bundle("b-dev-1", 1).unwrap();
        alice.init_outbound_session(&b_bundle, false).unwrap();

        let init = alice.encrypt_message_at("f6-ttl-b", "r1", b"init", t0).unwrap();
        bob.decrypt_envelope_at("ttl-init", "f6-ttl-a", &a_id, &init, t0).unwrap();
        let b_old_1 = bob.encrypt_message_at("f6-ttl-a", "r1", b"before-deadline", t0 + 1).unwrap();
        let b_old_2 = bob.encrypt_message_at("f6-ttl-a", "r1", b"at-deadline", t0 + 2).unwrap();

        alice.initiate_pq_rekey("f6-ttl-b").unwrap();
        let offer = alice.encrypt_message_at("f6-ttl-b", "r1", b"offer", t0 + 3).unwrap();
        bob.decrypt_envelope_at("ttl-offer", "f6-ttl-a", &a_id, &offer, t0 + 3).unwrap();
        let promo = bob.encrypt_message_at("f6-ttl-a", "r1", b"promo", t0 + 4).unwrap();
        let promote_at = t0 + 100;
        alice.decrypt_envelope_at("ttl-promo", "f6-ttl-b", &b_id, &promo, promote_at).unwrap();

        // 1 ms sebelum deadline masih berhasil didekripsi.
        assert_eq!(
            alice
                .decrypt_envelope_at("ttl-ok", "f6-ttl-b", &b_id, &b_old_1, promote_at + ttl - 1)
                .unwrap(),
            b"before-deadline"
        );
        // Tepat di deadline gagal jujur & previous_epoch dibersihkan.
        assert!(alice
            .decrypt_envelope_at("ttl-exp", "f6-ttl-b", &b_id, &b_old_2, promote_at + ttl)
            .is_err());
        assert_eq!(
            alice.load_peer_session("f6-ttl-b").unwrap().unwrap().pq_state.previous_epoch,
            None
        );

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_f6_legacy_pq_epoch_state_json_without_new_fields_gets_full_window() {
        let now_ms = 1_700_000_000_000i64;
        let legacy_json = r#"{
            "current_epoch": 2,
            "current_key": [2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2],
            "previous_epoch": 1,
            "previous_key": [1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1],
            "outbound_pq_ct": null,
            "pending_next_epoch": null,
            "last_acked_epoch": 2
        }"#;
        let mut state: crate::protocol_v2::pq_layer::PqEpochState =
            serde_json::from_str(legacy_json).unwrap();
        assert_eq!(state.ack_epoch_to_send, None);
        assert_eq!(state.previous_epoch_expires_at_ms, 0);
        assert_eq!(state.previous_epoch_current_messages_remaining, 0);

        state.normalize_and_expire_previous(now_ms);
        assert_eq!(state.previous_epoch, Some(1));
        assert_eq!(
            state.previous_epoch_expires_at_ms,
            now_ms + crate::protocol_v2::pq_layer::PQ_PREVIOUS_EPOCH_TTL_MS
        );
        assert_eq!(
            state.previous_epoch_current_messages_remaining,
            crate::protocol_v2::pq_layer::PQ_PREVIOUS_EPOCH_MAX_CURRENT_MESSAGES
        );
    }

    #[test]
    fn test_f6_ack_and_rekey_offer_in_same_envelope_preserves_new_outbound_ct() {
        let t0 = 1_700_000_000_000i64;
        let (a_path, a_store, alice) = new_peer("f6-combo-a", 0x67);
        let (b_path, b_store, bob) = new_peer("f6-combo-b", 0x68);
        let a_id = alice.local_identity().unwrap();
        let b_id = bob.local_identity().unwrap();
        let b_bundle = bob.export_signed_bundle("b-dev-1", 1).unwrap();
        alice.init_outbound_session(&b_bundle, false).unwrap();

        let init = alice.encrypt_message_at("f6-combo-b", "r1", b"init", t0).unwrap();
        bob.decrypt_envelope_at("combo-init", "f6-combo-a", &a_id, &init, t0).unwrap();

        // Bob sekaligus mengirim ack epoch 1 DAN tawaran rekey ke epoch 2 dalam 1 envelope.
        bob.initiate_pq_rekey("f6-combo-a").unwrap();
        let combo = bob.encrypt_message_at("f6-combo-a", "r1", b"ack1+offer2", t0 + 1).unwrap();
        assert_eq!(combo.header.pq_ack_epoch, Some(1));
        assert!(combo.header.pq_ephemeral_pk.is_some());

        alice.decrypt_envelope_at("combo-rx", "f6-combo-b", &b_id, &combo, t0 + 1).unwrap();
        let a_pq = alice.load_peer_session("f6-combo-b").unwrap().unwrap().pq_state;
        assert_eq!(a_pq.current_epoch, 2);
        assert_eq!(a_pq.previous_epoch, Some(1));
        // Ack epoch 1 tidak boleh menghapus outbound_pq_ct epoch 2.
        assert!(a_pq.outbound_pq_ct.is_some());
        assert_eq!(a_pq.ack_epoch_to_send, None);

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_f6_glare_convergence_arms_ack_and_retired_does_not_corrupt_winner() {
        let t0 = 1_700_000_000_000i64;
        let (p1_path, p1_store, p1) = new_peer("f6-glare-1", 0x69);
        let (p2_path, p2_store, p2) = new_peer("f6-glare-2", 0x6A);
        let id1 = p1.local_identity().unwrap();
        let id2 = p2.local_identity().unwrap();
        let b1 = p1.export_signed_bundle("d1", 1).unwrap();
        let b2 = p2.export_signed_bundle("d2", 1).unwrap();
        p1.init_outbound_session(&b2, false).unwrap();
        p2.init_outbound_session(&b1, false).unwrap();

        let m1 = p1.encrypt_message_at("f6-glare-2", "r1", b"from-1", t0).unwrap();
        let m2 = p2.encrypt_message_at("f6-glare-1", "r1", b"from-2", t0).unwrap();
        p1.decrypt_envelope_at("gl-m2", "f6-glare-2", &id2, &m2, t0).unwrap();
        p2.decrypt_envelope_at("gl-m1", "f6-glare-1", &id1, &m1, t0).unwrap();

        let (winner_ack, loser_ack) = if id1.x25519 < id2.x25519 {
            (
                p1.load_peer_session("f6-glare-2").unwrap().unwrap().pq_state.ack_epoch_to_send,
                p2.load_peer_session("f6-glare-1").unwrap().unwrap().pq_state.ack_epoch_to_send,
            )
        } else {
            (
                p2.load_peer_session("f6-glare-1").unwrap().unwrap().pq_state.ack_epoch_to_send,
                p1.load_peer_session("f6-glare-2").unwrap().unwrap().pq_state.ack_epoch_to_send,
            )
        };
        assert_eq!(winner_ack, None);
        assert_eq!(loser_ack, Some(1));

        drop(p1);
        drop(p2);
        drop(p1_store);
        drop(p2_store);
        cleanup_db(&p1_path);
        cleanup_db(&p2_path);
    }

    // ── Gelombang 2: Rust Core P0/P1 (R-C1..R-C5, R-H4/5/8, Sweep #1–#5) ───

    #[test]
    fn test_rc1_fallback_prekey_replay_and_epoch_downgrade_rejected() {
        let t0 = 1_700_000_000_000i64;
        let (a_path, a_store, alice) = new_peer("rc1-alice", 0x11);
        let (b_path, b_store, bob) = new_peer("rc1-bob", 0x12);
        let a_id = alice.local_identity().unwrap();
        let b_id = bob.local_identity().unwrap();

        let batch = bob.refill_prekeys_at("b-dev", 1, t0).unwrap();
        let mut fb_bundle = bob.export_signed_bundle("b-dev", 1).unwrap();
        bob.mark_prekeys_published_at(t0).unwrap();
        fb_bundle.olm_otk_key_id = batch.olm_fallback_key.key_id.clone();
        fb_bundle.olm_otk = batch.olm_fallback_key.public_key;
        fb_bundle.olm_otk_signature = batch.olm_fallback_key.signature.clone();
        fb_bundle.olm_otk_is_fallback = true;

        alice.init_outbound_session(&fb_bundle, false).unwrap();
        let pk_env = alice
            .encrypt_message_at("rc1-bob", "r1", b"first-fb", t0)
            .unwrap();
        assert!(pk_env.header.olm_is_prekey);
        assert_eq!(
            bob.decrypt_envelope_at("rc1-m1", "rc1-alice", &a_id, &pk_env, t0)
                .unwrap(),
            b"first-fb"
        );
        bob.ack_message_persisted("rc1-alice", "r1", "rc1-m1")
            .unwrap();

        // Bob membalas -> sesi aktif sudah konvergen; replay PreKey dengan message_id baru WAJIB ditolak.
        let reply = bob
            .encrypt_message_at("rc1-alice", "r1", b"bob-ack", t0 + 1)
            .unwrap();
        assert_eq!(
            alice
                .decrypt_envelope_at("rc1-r1", "rc1-bob", &b_id, &reply, t0 + 1)
                .unwrap(),
            b"bob-ack"
        );
        let replay_err = bob
            .decrypt_envelope_at("rc1-m1-replay", "rc1-alice", &a_id, &pk_env, t0 + 2)
            .unwrap_err();
        assert!(
            replay_err.contains("PREKEY_REJECTED") || replay_err.contains("PREKEY_REPLAY_REJECTED"),
            "unexpected err: {replay_err}"
        );

        // Bahkan sesudah reset_peer_session, replay PreKey lama tetap ditolak oleh v2_consumed_prekeys.
        bob.reset_peer_session("rc1-alice").unwrap();
        let replay_after_reset = bob
            .decrypt_envelope_at("rc1-m1-after-reset", "rc1-alice", &a_id, &pk_env, t0 + 3)
            .unwrap_err();
        assert!(replay_after_reset.contains("PREKEY_REPLAY_REJECTED"));

        // Downgrade epoch pada inisiasi PreKey awal (pq_epoch=2) wajib ditolak.
        let mut fake_ep = pk_env.clone();
        fake_ep.header.pq_epoch = 2;
        assert!(bob
            .decrypt_envelope_at("rc1-bad-ep", "rc1-alice", &a_id, &fake_ep, t0 + 4)
            .is_err());

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_rc2_pq_rekey_glare_converges_without_deadlock() {
        let t0 = 1_700_000_000_000i64;
        let (a_path, a_store, alice) = new_peer("rc2-alice", 0x21);
        let (b_path, b_store, bob) = new_peer("rc2-bob", 0x22);
        let a_id = alice.local_identity().unwrap();
        let b_id = bob.local_identity().unwrap();
        let b_bundle = bob.export_signed_bundle("b-dev", 1).unwrap();
        alice.init_outbound_session(&b_bundle, false).unwrap();

        let init = alice.encrypt_message_at("rc2-bob", "r1", b"init", t0).unwrap();
        bob.decrypt_envelope_at("rc2-init", "rc2-alice", &a_id, &init, t0).unwrap();
        let ack = bob.encrypt_message_at("rc2-alice", "r1", b"ack", t0 + 1).unwrap();
        alice.decrypt_envelope_at("rc2-ack", "rc2-bob", &b_id, &ack, t0 + 1).unwrap();

        // Keduanya memulai rekey epoch 2 secara bersamaan (glare rekey).
        alice.initiate_pq_rekey("rc2-bob").unwrap();
        bob.initiate_pq_rekey("rc2-alice").unwrap();
        let a_offer = alice
            .encrypt_message_at("rc2-bob", "r1", b"a-offer-2", t0 + 2)
            .unwrap();
        let b_offer = bob
            .encrypt_message_at("rc2-alice", "r1", b"b-offer-2", t0 + 2)
            .unwrap();

        assert_eq!(
            bob.decrypt_envelope_at("rc2-ao", "rc2-alice", &a_id, &a_offer, t0 + 3)
                .unwrap(),
            b"a-offer-2"
        );
        assert_eq!(
            alice
                .decrypt_envelope_at("rc2-bo", "rc2-bob", &b_id, &b_offer, t0 + 3)
                .unwrap(),
            b"b-offer-2"
        );

        let (winner, loser, w_user, l_user, w_id, l_id) = if a_id.x25519 < b_id.x25519 {
            (&alice, &bob, "rc2-alice", "rc2-bob", &a_id, &b_id)
        } else {
            (&bob, &alice, "rc2-bob", "rc2-alice", &b_id, &a_id)
        };
        assert_eq!(
            loser.load_peer_session(w_user).unwrap().unwrap().pq_state.current_epoch,
            2
        );
        assert!(winner
            .load_peer_session(l_user)
            .unwrap()
            .unwrap()
            .pq_state
            .pending_next_epoch
            .is_some());

        // Loser membalas di epoch 2 -> Winner mempromosikan pending_next_epoch dan konvergen!
        let l_ep2 = loser
            .encrypt_message_at(w_user, "r1", b"loser-ep2", t0 + 4)
            .unwrap();
        assert_eq!(l_ep2.header.pq_epoch, 2);
        assert_eq!(
            winner
                .decrypt_envelope_at("rc2-lep2", l_user, l_id, &l_ep2, t0 + 5)
                .unwrap(),
            b"loser-ep2"
        );
        let w_ep2 = winner
            .encrypt_message_at(l_user, "r1", b"winner-ep2", t0 + 6)
            .unwrap();
        assert_eq!(
            loser
                .decrypt_envelope_at("rc2-wep2", w_user, w_id, &w_ep2, t0 + 7)
                .unwrap(),
            b"winner-ep2"
        );

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_rc3_cross_room_and_cross_sender_redirect_rejected() {
        let t0 = 1_700_000_000_000i64;
        let (a_path, a_store, alice) = new_peer("rc3-alice", 0x31);
        let (b_path, b_store, bob) = new_peer("rc3-bob", 0x32);
        let a_id = alice.local_identity().unwrap();
        let b_bundle = bob.export_signed_bundle("b-dev", 1).unwrap();
        alice.init_outbound_session(&b_bundle, false).unwrap();

        let env = alice
            .encrypt_message_at("rc3-bob", "room-normal", b"secret", t0)
            .unwrap();

        // AAD utuh, tetapi expected_room_id berbeda -> ROOM_ID_MISMATCH.
        let room_err = bob
            .decrypt_envelope_at_with_context(
                "rc3-m1",
                "rc3-alice",
                &a_id,
                Some("room-guardian"),
                None,
                &env,
                t0,
            )
            .unwrap_err();
        assert!(room_err.contains("ROOM_ID_MISMATCH"));

        // expected sender (peer_user_id) berbeda -> SENDER_ID_MISMATCH.
        let sender_err = bob
            .decrypt_envelope_at_with_context(
                "rc3-m2",
                "rc3-mallory",
                &a_id,
                Some("room-normal"),
                None,
                &env,
                t0,
            )
            .unwrap_err();
        assert!(sender_err.contains("SENDER_ID_MISMATCH"));

        // Konteks sah tetap berhasil.
        assert_eq!(
            bob.decrypt_envelope_at_with_context(
                "rc3-m3",
                "rc3-alice",
                &a_id,
                Some("room-normal"),
                None,
                &env,
                t0,
            )
            .unwrap(),
            b"secret"
        );

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_rc4_staging_namespaced_hash_bound_and_post_identity_check() {
        let t0 = 1_700_000_000_000i64;
        let (a_path, a_store, alice) = new_peer("rc4-alice", 0x41);
        let (b_path, b_store, bob) = new_peer("rc4-bob", 0x42);
        let (c_path, c_store, charlie) = new_peer("rc4-charlie", 0x43);
        let a_id = alice.local_identity().unwrap();
        let c_id = charlie.local_identity().unwrap();
        let b_bundle = bob.export_signed_bundle("b-dev", 1).unwrap();
        alice.init_outbound_session(&b_bundle, false).unwrap();

        let env_a1 = alice
            .encrypt_message_at("rc4-bob", "room-a", b"alice-1", t0)
            .unwrap();
        let env_a2 = alice
            .encrypt_message_at("rc4-bob", "room-a", b"alice-2", t0 + 1)
            .unwrap();

        assert_eq!(
            bob.decrypt_envelope_at("shared-id", "rc4-alice", &a_id, &env_a1, t0)
                .unwrap(),
            b"alice-1"
        );

        // Identitas salah pada message_id yang sama WAJIB gagal PEER_IDENTITY_CHANGED sebelum membaca staging.
        let id_err = bob
            .decrypt_envelope_at("shared-id", "rc4-alice", &c_id, &env_a1, t0)
            .unwrap_err();
        assert!(id_err.contains("PEER_IDENTITY_CHANGED"));

        // Amplop berbeda memakai ulang message_id di room+peer yang sama -> STAGING_ENVELOPE_MISMATCH.
        let hash_err = bob
            .decrypt_envelope_at("shared-id", "rc4-alice", &a_id, &env_a2, t0 + 1)
            .unwrap_err();
        assert!(hash_err.contains("STAGING_ENVELOPE_MISMATCH"));

        // Peer berbeda (Charlie) memakai message_id sama TIDAK mengembalikan plaintext Alice.
        let b_bundle_2 = bob.export_signed_bundle("b-dev", 1).unwrap();
        charlie.init_outbound_session(&b_bundle_2, false).unwrap();
        let env_c1 = charlie
            .encrypt_message_at("rc4-bob", "room-c", b"charlie-1", t0 + 2)
            .unwrap();
        assert_eq!(
            bob.decrypt_envelope_at("shared-id", "rc4-charlie", &c_id, &env_c1, t0 + 2)
                .unwrap(),
            b"charlie-1"
        );

        let alice_key =
            crate::protocol_v2::store::dm_staging_key("rc4-bob", "rc4-alice", "room-a", "shared-id");
        let charlie_key = crate::protocol_v2::store::dm_staging_key(
            "rc4-bob",
            "rc4-charlie",
            "room-c",
            "shared-id",
        );
        let pending_both = bob.list_pending_staged_messages().unwrap();
        assert!(pending_both.contains(&alice_key), "got: {pending_both:?}");
        assert!(pending_both.contains(&charlie_key), "got: {pending_both:?}");
        // Ack Alice room-a TIDAK boleh menghapus staging Charlie room-c dengan message_id sama.
        assert!(bob
            .ack_message_persisted("rc4-alice", "room-a", "shared-id")
            .unwrap());
        assert_eq!(
            bob.list_pending_staged_messages().unwrap(),
            vec![charlie_key]
        );
        assert!(bob
            .ack_message_persisted("rc4-charlie", "room-c", "shared-id")
            .unwrap());
        assert!(bob.list_pending_staged_messages().unwrap().is_empty());

        drop(alice);
        drop(bob);
        drop(charlie);
        drop(a_store);
        drop(b_store);
        drop(c_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
        cleanup_db(&c_path);
    }

    #[test]
    fn test_rc5_inner_header_binding_olm_dh_outer_key_and_pq_sk_rotation() {
        let t0 = 1_700_000_000_000i64;
        // 1. Inner header binding menolak mutasi header luar walau outer key diketahui.
        let hdr_orig = V2EnvelopeHeader {
            v: 2,
            sender_id: "alice".to_string(),
            room_id: "room-normal".to_string(),
            pq_epoch: 1,
            pq_ct: None,
            pq_ephemeral_pk: None,
            pq_ephemeral_sig: None,
            pq_ack_epoch: None,
            olm_is_prekey: false,
        };
        let mut hdr_swap = hdr_orig.clone();
        hdr_swap.room_id = "room-guardian".to_string();
        let packed = crate::protocol_v2::pq_layer::pack_inner_plaintext(&hdr_orig, b"payload");
        assert_eq!(
            crate::protocol_v2::pq_layer::unpack_and_verify_inner_plaintext(&hdr_orig, &packed)
                .unwrap(),
            b"payload"
        );
        let bind_err =
            crate::protocol_v2::pq_layer::unpack_and_verify_inner_plaintext(&hdr_swap, &packed)
                .unwrap_err();
        assert!(bind_err.contains("INNER_HEADER_BINDING_MISMATCH"));

        // 2. derive_pq_outer_key bergantung pada olm_dh dan prev_outer_key (bukan ss_mlkem saja).
        let ss = [0xAAu8; 32];
        let dh1 = [0x11u8; 32];
        let dh2 = [0x22u8; 32];
        let prev = [0x33u8; 32];
        let tx = [0x44u8; 32];
        assert_ne!(
            *crate::protocol_v2::pq_layer::derive_pq_outer_key(&ss, &dh1, &[0u8; 32], &tx),
            *crate::protocol_v2::pq_layer::derive_pq_outer_key(&ss, &dh2, &[0u8; 32], &tx)
        );
        assert_ne!(
            *crate::protocol_v2::pq_layer::derive_pq_outer_key(&ss, &dh1, &[0u8; 32], &tx),
            *crate::protocol_v2::pq_layer::derive_pq_outer_key(&ss, &dh1, &prev, &tx)
        );

        // 3. Rotasi pq_sk menjaga jendela grace 7 hari untuk pesan in-flight.
        let (a_path, a_store, alice) = new_peer("rc5-alice", 0x51);
        let (b_path, b_store, bob) = new_peer("rc5-bob", 0x52);
        let a_id = alice.local_identity().unwrap();
        let old_bundle = bob.export_signed_bundle("b-dev", 1).unwrap();
        alice.init_outbound_session(&old_bundle, false).unwrap();
        let inflight = alice
            .encrypt_message_at("rc5-bob", "r1", b"before-pq-rotate", t0)
            .unwrap();
        bob.rotate_pq_key_at(t0).unwrap();
        let new_bundle = bob.export_signed_bundle("b-dev", 1).unwrap();
        assert_ne!(new_bundle.pq_pk, old_bundle.pq_pk);
        assert_eq!(
            bob.decrypt_envelope_at("rc5-m1", "rc5-alice", &a_id, &inflight, t0 + 1000)
                .unwrap(),
            b"before-pq-rotate"
        );

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_rh4_rh5_rh8_zeroize_all_clears_engines_and_poisoned_mutex_recovers() {
        let _lock = crate::api::memory_guard::TEST_REGISTRY_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let db_path = temp_db_path("rh4_engine");
        cleanup_db(&db_path);
        let slot = crate::api::memory_guard::store_secure_key(vec![0x77u8; 32]).unwrap();
        let handle = crate::api::protocol_v2_api::v2_init_engine(
            "rh4-user".to_string(),
            db_path.to_string_lossy().to_string(),
            slot,
        )
        .unwrap();
        assert!(crate::api::protocol_v2_api::v2_local_identity(handle).is_ok());

        // zeroize_all_keys wajib sekaligus membersihkan ENGINE_REGISTRY.
        let _ = crate::api::memory_guard::zeroize_all_keys();
        assert!(crate::api::protocol_v2_api::v2_local_identity(handle).is_err());
        assert!(!crate::api::memory_guard::has_secure_key(slot));
        cleanup_db(&db_path);
    }

    #[test]
    fn test_sweep_1_to_5_init_overwrite_bundle_user_binding_rekey_poison_and_fallback_rotation() {
        let t0 = 1_700_000_000_000i64;
        let (a_path, a_store, alice) = new_peer("sw-alice", 0x61);
        let (b_path, b_store, bob) = new_peer("sw-bob", 0x62);
        let a_id = alice.local_identity().unwrap();
        let b_bundle1 = bob.export_signed_bundle("b-dev", 1).unwrap();
        let b_bundle2 = bob.export_signed_bundle("b-dev", 1).unwrap();

        // Sweep #2: verify_bundle menolak versi != 2, user_id salah, atau device_id kosong.
        let mut bad_ver = b_bundle1.clone();
        bad_ver.bundle_version = 1;
        assert!(bad_ver.verify_bundle_for_user(Some("sw-bob"), 1, 1).is_err());
        assert!(b_bundle1.verify_bundle_for_user(Some("sw-other"), 1, 1).is_err());
        let mut empty_dev = b_bundle1.clone();
        empty_dev.device_id = " ".to_string();
        assert!(empty_dev.verify_bundle_for_user(Some("sw-bob"), 1, 1).is_err());

        // Sweep #1: init_outbound_session menolak menimpa sesi hidup tanpa reset/allow_identity_change.
        alice.init_outbound_session(&b_bundle1, false).unwrap();
        let overwrite_err = alice.init_outbound_session(&b_bundle2, false).unwrap_err();
        assert!(overwrite_err.contains("SESSION_ALREADY_EXISTS"));

        // Sweep #3: kontak masuk pertama gagal bila identitas != peer_bundle yang diberikan.
        let (c_path, c_store, charlie) = new_peer("sw-charlie", 0x63);
        let c_bundle = charlie.export_signed_bundle("c-dev", 1).unwrap();
        let m_from_a = alice.encrypt_message_at("sw-bob", "r1", b"hi", t0).unwrap();
        let mismatch_err = bob
            .decrypt_envelope_at_with_context(
                "sw-m1",
                "sw-alice",
                &a_id,
                Some("r1"),
                Some(&c_bundle),
                &m_from_a,
                t0,
            )
            .unwrap_err();
        assert!(mismatch_err.contains("user_id bundle") || mismatch_err.contains("PEER_IDENTITY_BUNDLE_MISMATCH"));

        // Sweep #4: pesan racun rekey (pk tanpa sig) ditolak.
        let mut poison = alice.encrypt_message_at("sw-bob", "r1", b"poison", t0 + 1).unwrap();
        poison.header.pq_ephemeral_pk = Some(vec![0u8; crate::protocol_v2::pq_layer::MLKEM768_PK_LEN]);
        poison.header.pq_ephemeral_sig = None;
        assert!(bob
            .decrypt_envelope_at("sw-poison", "sw-alice", &a_id, &poison, t0 + 1)
            .is_err());

        // Sweep #5: fallback_rotated_at_ms == 0 dianggap kedaluwarsa & mark_prekeys_published tidak mereset tanpa rotasi nyata.
        let mut b_acc = b_store.load_account("sw-bob").unwrap().unwrap();
        b_acc.fallback_rotated_at_ms = 0;
        b_acc.fallback_used = true;
        b_acc.pending_fallback_publish = false;
        b_store.save_account("sw-bob", &b_acc).unwrap();
        bob.mark_prekeys_published_at(t0).unwrap();
        assert!(bob.needs_fallback_rotation_at(t0).unwrap());

        drop(alice);
        drop(bob);
        drop(charlie);
        drop(a_store);
        drop(b_store);
        drop(c_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
        cleanup_db(&c_path);
    }

    // ── Gelombang 2 Repair Regression Tests ────────────────────────────────

    #[test]
    fn test_wave2_separate_identity_change_and_session_overwrite_consents() {
        let (a_path, a_store, alice) = new_peer("w2c-alice", 0x71);
        let (b1_path, b1_store, bob_old) = new_peer("w2c-bob", 0x72);
        let (b2_path, b2_store, bob_new) = new_peer("w2c-bob", 0x73);

        let b1_bundle1 = bob_old.export_signed_bundle("b-dev-1", 1).unwrap();
        let b1_bundle2 = bob_old.export_signed_bundle("b-dev-1", 1).unwrap();
        let b2_bundle = bob_new.export_signed_bundle("b-dev-2", 2).unwrap();

        // Inisiasi awal berhasil dengan kedua izin = false.
        assert!(!alice
            .init_outbound_session_for_peer(&b1_bundle1, Some("w2c-bob"), false, false)
            .unwrap());

        // Identitas sama: allow_identity_change=true TANPA allow_session_overwrite=true WAJIB ditolak.
        let ow_err = alice
            .init_outbound_session_for_peer(&b1_bundle2, Some("w2c-bob"), true, false)
            .unwrap_err();
        assert!(ow_err.contains("SESSION_ALREADY_EXISTS"), "got: {ow_err}");

        // Identitas sama: allow_identity_change=false DENGAN allow_session_overwrite=true diizinkan.
        assert!(!alice
            .init_outbound_session_for_peer(&b1_bundle2, Some("w2c-bob"), false, true)
            .unwrap());

        // Identitas berbeda: allow_session_overwrite=true TANPA allow_identity_change=true WAJIB ditolak.
        let id_err = alice
            .init_outbound_session_for_peer(&b2_bundle, Some("w2c-bob"), false, true)
            .unwrap_err();
        assert!(id_err.contains("PEER_IDENTITY_CHANGED"), "got: {id_err}");

        // Identitas berbeda: allow_identity_change=true TANPA allow_session_overwrite=true diizinkan & lapor changed=true.
        assert!(alice
            .init_outbound_session_for_peer(&b2_bundle, Some("w2c-bob"), true, false)
            .unwrap());

        drop(alice);
        drop(bob_old);
        drop(bob_new);
        drop(a_store);
        drop(b1_store);
        drop(b2_store);
        cleanup_db(&a_path);
        cleanup_db(&b1_path);
        cleanup_db(&b2_path);
    }

    #[test]
    fn test_wave2_ack_staging_per_namespace_isolated_dm_and_group() {
        let t0 = 1_700_000_000_000i64;
        let (a_path, a_store, alice) = new_peer("w2ns-alice", 0x74);
        let (b_path, b_store, bob) = new_peer("w2ns-bob", 0x75);
        let a_id = alice.local_identity().unwrap();
        let b_bundle = bob.export_signed_bundle("b-dev", 1).unwrap();
        alice.init_outbound_session(&b_bundle, false).unwrap();

        let alice_grp = GroupSenderKeyEngine::new("w2ns-alice", a_store.clone());
        let bob_grp = GroupSenderKeyEngine::new("w2ns-bob", b_store.clone());
        let skdm = alice_grp.ensure_our_sender_key("grp-1", t0).unwrap();
        assert!(bob_grp.register_sender_key_state(&skdm, t0).unwrap());

        let env_norm = alice
            .encrypt_message_at("w2ns-bob", "room-normal", b"dm-normal", t0)
            .unwrap();
        let env_guard = alice
            .encrypt_message_at("w2ns-bob", "room-guardian", b"dm-guardian", t0 + 1)
            .unwrap();
        let env_grp = alice_grp
            .encrypt_group_message("grp-1", b"group-msg", t0 + 2)
            .unwrap();

        let shared_id = "dup-42";
        assert_eq!(
            bob.decrypt_envelope_at(shared_id, "w2ns-alice", &a_id, &env_norm, t0)
                .unwrap(),
            b"dm-normal"
        );
        assert_eq!(
            bob.decrypt_envelope_at(shared_id, "w2ns-alice", &a_id, &env_guard, t0 + 1)
                .unwrap(),
            b"dm-guardian"
        );
        assert_eq!(
            bob_grp
                .decrypt_group_message_with_context(
                    shared_id,
                    Some("grp-1"),
                    Some("w2ns-alice"),
                    &env_grp,
                    t0 + 2,
                )
                .unwrap(),
            b"group-msg"
        );
        assert_eq!(b_store.list_staged_keys().unwrap().len(), 3);

        // Ack DM room-normal hanya menghapus DM room-normal.
        assert!(bob
            .ack_message_persisted("w2ns-alice", "room-normal", shared_id)
            .unwrap());
        assert_eq!(b_store.list_staged_keys().unwrap().len(), 2);
        assert_eq!(
            bob.decrypt_envelope_at(shared_id, "w2ns-alice", &a_id, &env_guard, t0 + 3)
                .unwrap(),
            b"dm-guardian"
        );
        assert_eq!(
            bob_grp
                .decrypt_group_message_with_context(
                    shared_id,
                    Some("grp-1"),
                    Some("w2ns-alice"),
                    &env_grp,
                    t0 + 3,
                )
                .unwrap(),
            b"group-msg"
        );

        // Ack Grup hanya menghapus Grup; DM room-guardian masih utuh.
        assert!(bob_grp
            .ack_message_persisted("grp-1", "w2ns-alice", shared_id)
            .unwrap());
        assert_eq!(b_store.list_staged_keys().unwrap().len(), 1);
        assert_eq!(
            bob.decrypt_envelope_at(shared_id, "w2ns-alice", &a_id, &env_guard, t0 + 4)
                .unwrap(),
            b"dm-guardian"
        );

        // Ack DM room-guardian mengosongkan staging.
        assert!(bob
            .ack_message_persisted("w2ns-alice", "room-guardian", shared_id)
            .unwrap());
        assert!(b_store.list_staged_keys().unwrap().is_empty());

        drop(alice_grp);
        drop(bob_grp);
        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_wave2_legacy_account_pq_rotation_initialized_and_rotates_after_30_days() {
        let day_ms = 24 * 60 * 60 * 1000i64;
        let t0 = 1_700_000_000_000i64;

        // Path A: open_or_create_at mem-backfill pq_rotated_at_ms == 0 pada akun lama.
        let (a_path, a_store, alice) = new_peer("w2pq-a", 0x76);
        let (sender_path, sender_store, sender) = new_peer("w2pq-sender", 0x77);
        let sender_id = sender.local_identity().unwrap();
        let old_bundle = alice.export_signed_bundle("a-dev", 1).unwrap();
        sender.init_outbound_session(&old_bundle, false).unwrap();
        let inflight_env = sender
            .encrypt_message_at("w2pq-a", "r1", b"inflight-pre-rot", t0)
            .unwrap();

        let mut legacy_a = a_store.load_account("w2pq-a").unwrap().unwrap();
        legacy_a.pq_rotated_at_ms = 0;
        let old_pq_pk = legacy_a.pq_pk.clone();
        a_store.save_account("w2pq-a", &legacy_a).unwrap();
        drop(alice);

        let alice_reopened =
            VodozemacPqEngine::open_or_create_at("w2pq-a", a_store.clone(), t0).unwrap();
        assert_eq!(
            a_store.load_account("w2pq-a").unwrap().unwrap().pq_rotated_at_ms,
            t0
        );
        // Hari ke-29: belum berotasi.
        let b29 = alice_reopened
            .refill_prekeys_at("a-dev", 5, t0 + 29 * day_ms)
            .unwrap();
        assert_eq!(b29.pq_pk, old_pq_pk);
        // Hari ke-30: wajib berotasi dan tetap mendekripsi pesan in-flight selama grace.
        let b30 = alice_reopened
            .refill_prekeys_at("a-dev", 5, t0 + 30 * day_ms)
            .unwrap();
        assert_ne!(b30.pq_pk, old_pq_pk);
        assert_eq!(
            alice_reopened
                .decrypt_envelope_at("w2pq-m1", "w2pq-sender", &sender_id, &inflight_env, t0 + 30 * day_ms)
                .unwrap(),
            b"inflight-pre-rot"
        );

        // Path B: engine yang sudah terbuka dengan pq_rotated_at_ms == 0 diinisialisasi di refill_prekeys_at.
        let (b_path, b_store, bob) = new_peer("w2pq-b", 0x78);
        let mut legacy_b = b_store.load_account("w2pq-b").unwrap().unwrap();
        legacy_b.pq_rotated_at_ms = 0;
        let old_bob_pq = legacy_b.pq_pk.clone();
        b_store.save_account("w2pq-b", &legacy_b).unwrap();

        let ref_init = bob.refill_prekeys_at("b-dev", 5, t0).unwrap();
        assert_eq!(ref_init.pq_pk, old_bob_pq);
        assert_eq!(
            b_store.load_account("w2pq-b").unwrap().unwrap().pq_rotated_at_ms,
            t0
        );
        let ref_30 = bob.refill_prekeys_at("b-dev", 5, t0 + 30 * day_ms).unwrap();
        assert_ne!(ref_30.pq_pk, old_bob_pq);

        drop(alice_reopened);
        drop(sender);
        drop(bob);
        drop(a_store);
        drop(sender_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&sender_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_wave2_fallback_does_not_reset_without_actual_rotation() {
        let t0 = 1_700_000_000_000i64;
        let (b_path, b_store, bob) = new_peer("w2fb-bob", 0x79);
        let (a_path, a_store, alice) = new_peer("w2fb-alice", 0x7A);
        let a_id = alice.local_identity().unwrap();

        // (a) Fallback baru belum pernah di-publish; alice langsung memakai fallback sebelum publish!
        let batch_init = bob.refill_prekeys_at("b-dev", 2, t0).unwrap();
        let base_bundle = bob.export_signed_bundle("b-dev", 1).unwrap();
        let mut fb_bundle = base_bundle.clone();
        fb_bundle.olm_otk_key_id = batch_init.olm_fallback_key.key_id.clone();
        fb_bundle.olm_otk = batch_init.olm_fallback_key.public_key;
        fb_bundle.olm_otk_signature = batch_init.olm_fallback_key.signature.clone();
        fb_bundle.olm_otk_is_fallback = true;

        alice.init_outbound_session(&fb_bundle, false).unwrap();
        let first_fb_msg = alice
            .encrypt_message_at("w2fb-bob", "r1", b"pakai-fb-sebelum-publish", t0 + 1)
            .unwrap();
        assert_eq!(
            bob.decrypt_envelope_at("w2fb-m1", "w2fb-alice", &a_id, &first_fb_msg, t0 + 1)
                .unwrap(),
            b"pakai-fb-sebelum-publish"
        );
        assert!(bob.needs_fallback_rotation_at(t0 + 2).unwrap());

        // Publish OTK lama yang tidak merotasi fallback TIDAK boleh mereset fallback_used.
        bob.mark_prekeys_published_at(t0 + 3).unwrap();
        assert!(bob.needs_fallback_rotation_at(t0 + 3).unwrap());
        assert!(b_store.load_account("w2fb-bob").unwrap().unwrap().fallback_used);

        // (b) Bahkan bila account.fallback_key() non-empty tetapi pending_fallback_publish=false,
        //     mark_prekeys_published_at tidak boleh mereset fallback_used/fallback_rotated_at_ms.
        let mut raw_acc = b_store.load_account("w2fb-bob").unwrap().unwrap();
        let mut olm_acc = Account::from_pickle(raw_acc.account_pickle);
        olm_acc.generate_fallback_key();
        raw_acc.account_pickle = olm_acc.pickle();
        raw_acc.fallback_used = true;
        raw_acc.fallback_rotated_at_ms = 0;
        raw_acc.pending_fallback_publish = false;
        raw_acc.pending_fallback_key_id = None;
        b_store.save_account("w2fb-bob", &raw_acc).unwrap();

        bob.mark_prekeys_published_at(t0 + 4).unwrap();
        let after_stale = b_store.load_account("w2fb-bob").unwrap().unwrap();
        assert!(after_stale.fallback_used);
        assert_eq!(after_stale.fallback_rotated_at_ms, 0);
        assert!(bob.needs_fallback_rotation_at(t0 + 4).unwrap());

        // Rotasi nyata lewat refill_prekeys_at menghasilkan key_id baru -> publish mereset state.
        let batch_rot = bob.refill_prekeys_at("b-dev", 2, t0 + 5).unwrap();
        assert_ne!(batch_rot.olm_fallback_key.key_id, batch_init.olm_fallback_key.key_id);
        bob.mark_prekeys_published_at(t0 + 6).unwrap();
        assert!(!bob.needs_fallback_rotation_at(t0 + 6).unwrap());

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_wave2_malformed_pq_rekey_offer_ignored_without_killing_valid_message() {
        let t0 = 1_700_000_000_000i64;
        let (a_path, a_store, alice) = new_peer("w2rk-alice", 0x7B);
        let (b_path, b_store, bob) = new_peer("w2rk-bob", 0x7C);
        let a_id = alice.local_identity().unwrap();
        let b_bundle = bob.export_signed_bundle("b-dev", 1).unwrap();
        alice.init_outbound_session(&b_bundle, false).unwrap();

        // Bangun sesi konvergen awal di epoch 1.
        let init_env = alice.encrypt_message_at("w2rk-bob", "r1", b"init", t0).unwrap();
        assert_eq!(
            bob.decrypt_envelope_at("w2rk-init", "w2rk-alice", &a_id, &init_env, t0)
                .unwrap(),
            b"init"
        );

        let seal_authenticated_with_header = |pk: Option<Vec<u8>>,
                                              sig: Option<Vec<u8>>,
                                              body: &[u8]|
         -> V2WireEnvelope {
            let mut sess_state = a_store.load_session("w2rk-bob").unwrap().unwrap();
            let mut session = Session::from_pickle(sess_state.session_pickle);
            let header = V2EnvelopeHeader {
                v: 2,
                sender_id: "w2rk-alice".to_string(),
                room_id: "r1".to_string(),
                pq_epoch: sess_state.pq_state.current_epoch,
                pq_ct: None,
                pq_ephemeral_pk: pk,
                pq_ephemeral_sig: sig,
                pq_ack_epoch: None,
                olm_is_prekey: !session.has_received_message(),
            };
            let inner = crate::protocol_v2::pq_layer::pack_inner_plaintext(&header, body);
            let olm_msg = session.encrypt(&inner).unwrap();
            let olm_bytes = serde_json::to_vec(&olm_msg).unwrap();
            let env = seal_outer(&sess_state.pq_state.current_key, header, &olm_bytes).unwrap();
            sess_state.session_pickle = session.pickle();
            a_store.save_session("w2rk-bob", &sess_state).unwrap();
            env
        };

        // (a) pk tanpa sig
        let env_unpaired = seal_authenticated_with_header(
            Some(vec![0x11u8; crate::protocol_v2::pq_layer::MLKEM768_PK_LEN]),
            None,
            b"sah-unpaired",
        );
        assert_eq!(
            bob.decrypt_envelope_at("w2rk-u", "w2rk-alice", &a_id, &env_unpaired, t0 + 1)
                .unwrap(),
            b"sah-unpaired"
        );

        // (b) sig salah (64 byte nol)
        let env_bad_sig = seal_authenticated_with_header(
            Some(vec![0x22u8; crate::protocol_v2::pq_layer::MLKEM768_PK_LEN]),
            Some(vec![0u8; 64]),
            b"sah-badsig",
        );
        assert_eq!(
            bob.decrypt_envelope_at("w2rk-bs", "w2rk-alice", &a_id, &env_bad_sig, t0 + 2)
                .unwrap(),
            b"sah-badsig"
        );

        // (c) pk ML-KEM tidak valid (panjang salah)
        let env_bad_pk = seal_authenticated_with_header(
            Some(vec![0x33u8; 10]),
            Some(vec![0x44u8; 64]),
            b"sah-badpk",
        );
        assert_eq!(
            bob.decrypt_envelope_at("w2rk-bp", "w2rk-alice", &a_id, &env_bad_pk, t0 + 3)
                .unwrap(),
            b"sah-badpk"
        );

        // Epoch Bob tidak berubah / tidak rusak oleh tiga tawaran cacat di atas.
        assert_eq!(
            bob.load_peer_session("w2rk-alice")
                .unwrap()
                .unwrap()
                .pq_state
                .current_epoch,
            1
        );

        // Rekey sah sesudahnya tetap naik mulus ke epoch 2.
        alice.initiate_pq_rekey("w2rk-bob").unwrap();
        let valid_rekey = alice
            .encrypt_message_at("w2rk-bob", "r1", b"rekey-valid", t0 + 4)
            .unwrap();
        assert_eq!(
            bob.decrypt_envelope_at("w2rk-ok", "w2rk-alice", &a_id, &valid_rekey, t0 + 4)
                .unwrap(),
            b"rekey-valid"
        );
        assert_eq!(
            bob.load_peer_session("w2rk-alice")
                .unwrap()
                .unwrap()
                .pq_state
                .current_epoch,
            2
        );

        drop(alice);
        drop(bob);
        drop(a_store);
        drop(b_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
    }

    #[test]
    fn test_wave2_group_staging_namespaced_hash_bound_and_verified_before_cache() {
        let now = 1_766_244_000_000i64;
        let a_path = temp_db_path("w2gs_a");
        let b_path = temp_db_path("w2gs_b");
        let c_path = temp_db_path("w2gs_c");
        cleanup_db(&a_path);
        cleanup_db(&b_path);
        cleanup_db(&c_path);

        let a_store = Arc::new(CryptoStore::open(&a_path, [0x7Du8; 32]).unwrap());
        let b_store = Arc::new(CryptoStore::open(&b_path, [0x7Eu8; 32]).unwrap());
        let c_store = Arc::new(CryptoStore::open(&c_path, [0x7Fu8; 32]).unwrap());
        let alice = GroupSenderKeyEngine::new("w2gs-alice", a_store.clone());
        let bob = GroupSenderKeyEngine::new("w2gs-bob", b_store.clone());
        let charlie = GroupSenderKeyEngine::new("w2gs-charlie", c_store.clone());

        let skdm_a1 = alice.ensure_our_sender_key("grp-1", now).unwrap();
        let skdm_a2 = alice.ensure_our_sender_key("grp-2", now).unwrap();
        let skdm_c1 = charlie.ensure_our_sender_key("grp-1", now).unwrap();
        assert!(bob.register_sender_key_state(&skdm_a1, now).unwrap());
        assert!(bob.register_sender_key_state(&skdm_a2, now).unwrap());
        assert!(bob.register_sender_key_state(&skdm_c1, now).unwrap());

        let env_a1 = alice.encrypt_group_message("grp-1", b"a-grp1-1", now + 1).unwrap();
        let env_a1_dup = alice.encrypt_group_message("grp-1", b"a-grp1-2", now + 2).unwrap();
        let env_a2 = alice.encrypt_group_message("grp-2", b"a-grp2-1", now + 3).unwrap();
        let env_c1 = charlie.encrypt_group_message("grp-1", b"c-grp1-1", now + 4).unwrap();

        assert_eq!(
            bob.decrypt_group_message_with_context(
                "shared-g",
                Some("grp-1"),
                Some("w2gs-alice"),
                &env_a1,
                now + 5,
            )
            .unwrap(),
            b"a-grp1-1"
        );

        // Signature palsu dengan message_id sama wajib gagal SEBELUM membaca cache staging.
        let mut forged = env_a1.clone();
        forged.sig = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==".to_string();
        assert!(bob
            .decrypt_group_message_with_context(
                "shared-g",
                Some("grp-1"),
                Some("w2gs-alice"),
                &forged,
                now + 6,
            )
            .is_err());

        // Amplop sah berbeda memakai message_id sama di (grp-1, alice) -> STAGING_ENVELOPE_MISMATCH.
        let hash_err = bob
            .decrypt_group_message_with_context(
                "shared-g",
                Some("grp-1"),
                Some("w2gs-alice"),
                &env_a1_dup,
                now + 7,
            )
            .unwrap_err();
        assert!(hash_err.contains("STAGING_ENVELOPE_MISMATCH"), "got: {hash_err}");

        // Grup berbeda & pengirim berbeda memakai message_id sama terisolasi penuh.
        assert_eq!(
            bob.decrypt_group_message_with_context(
                "shared-g",
                Some("grp-2"),
                Some("w2gs-alice"),
                &env_a2,
                now + 8,
            )
            .unwrap(),
            b"a-grp2-1"
        );
        assert_eq!(
            bob.decrypt_group_message_with_context(
                "shared-g",
                Some("grp-1"),
                Some("w2gs-charlie"),
                &env_c1,
                now + 9,
            )
            .unwrap(),
            b"c-grp1-1"
        );
        assert_eq!(b_store.list_staged_keys().unwrap().len(), 3);

        // Ack (grp-1, alice) tidak menyentuh (grp-2, alice) maupun (grp-1, charlie).
        assert!(bob.ack_message_persisted("grp-1", "w2gs-alice", "shared-g").unwrap());
        assert_eq!(b_store.list_staged_keys().unwrap().len(), 2);
        assert!(bob.ack_message_persisted("grp-2", "w2gs-alice", "shared-g").unwrap());
        assert_eq!(b_store.list_staged_keys().unwrap().len(), 1);
        assert!(bob.ack_message_persisted("grp-1", "w2gs-charlie", "shared-g").unwrap());
        assert!(b_store.list_staged_keys().unwrap().is_empty());

        drop(alice);
        drop(bob);
        drop(charlie);
        drop(a_store);
        drop(b_store);
        drop(c_store);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
        cleanup_db(&c_path);
    }

    #[test]
    fn test_caveat_w2_consent_matrix_identity_and_session_overwrite() {
        // Matriks lengkap:
        // session_exists (false/true) x identity_changed (false/true)
        // x allow_identity_change (false/true) x allow_session_overwrite (false/true).
        let (b1_path, b1_store, bob_old) = new_peer("cw2m-bob", 0x81);
        let (b2_path, b2_store, bob_new) = new_peer("cw2m-bob", 0x82);
        let b1_bundle_init = bob_old.export_signed_bundle("b-dev-1", 1).unwrap();
        let b1_bundle_same = bob_old.export_signed_bundle("b-dev-1", 1).unwrap();
        let b2_bundle_new = bob_new.export_signed_bundle("b-dev-2", 2).unwrap();

        let mut case_idx = 0u8;
        for session_exists in [false, true] {
            for identity_changed in [false, true] {
                if !session_exists && identity_changed {
                    // Identitas tidak bisa dianggap "berubah" bila sesi belum pernah ada.
                    continue;
                }
                for allow_id in [false, true] {
                    for allow_ow in [false, true] {
                        case_idx += 1;
                        let tag = format!("cw2m-a-{case_idx}");
                        let (a_path, a_store, alice) = new_peer(&tag, 0x90 + case_idx);
                        if session_exists {
                            assert!(!alice
                                .init_outbound_session_for_peer(
                                    &b1_bundle_init,
                                    Some("cw2m-bob"),
                                    false,
                                    false,
                                )
                                .unwrap());
                        }
                        let target_bundle = if identity_changed {
                            &b2_bundle_new
                        } else {
                            &b1_bundle_same
                        };
                        let res = alice.init_outbound_session_for_peer(
                            target_bundle,
                            Some("cw2m-bob"),
                            allow_id,
                            allow_ow,
                        );
                        match (session_exists, identity_changed, allow_id, allow_ow) {
                            (false, false, _, _) => {
                                assert_eq!(
                                    res.unwrap(),
                                    false,
                                    "session baru harus sukses (allow_id={allow_id}, allow_ow={allow_ow})"
                                );
                            }
                            (true, false, _, false) => {
                                let err = res.unwrap_err();
                                assert!(
                                    err.contains("SESSION_ALREADY_EXISTS"),
                                    "harus SESSION_ALREADY_EXISTS (allow_id={allow_id}, allow_ow={allow_ow}), got: {err}"
                                );
                            }
                            (true, false, _, true) => {
                                assert_eq!(
                                    res.unwrap(),
                                    false,
                                    "timpa sesi identitas sama harus sukses (allow_id={allow_id})"
                                );
                            }
                            (true, true, false, _) => {
                                let err = res.unwrap_err();
                                assert!(
                                    err.contains("PEER_IDENTITY_CHANGED"),
                                    "harus PEER_IDENTITY_CHANGED (allow_id={allow_id}, allow_ow={allow_ow}), got: {err}"
                                );
                            }
                            (true, true, true, _) => {
                                assert_eq!(
                                    res.unwrap(),
                                    true,
                                    "ganti identitas eksplisit harus sukses (allow_ow={allow_ow})"
                                );
                            }
                            _ => unreachable!(),
                        }
                        drop(alice);
                        drop(a_store);
                        cleanup_db(&a_path);
                    }
                }
            }
        }

        drop(bob_old);
        drop(bob_new);
        drop(b1_store);
        drop(b2_store);
        cleanup_db(&b1_path);
        cleanup_db(&b2_path);
    }

    #[test]
    fn test_reset_peer_session_preserves_matching_identity_and_bundle_floor() {
        let a_path = temp_db_path("floor_alice");
        let b1_path = temp_db_path("floor_bob1");
        let b2_path = temp_db_path("floor_bob2");
        cleanup_db(&a_path);
        cleanup_db(&b1_path);
        cleanup_db(&b2_path);

        let a_store = Arc::new(CryptoStore::open(&a_path, [0x41u8; 32]).unwrap());
        let b1_store = Arc::new(CryptoStore::open(&b1_path, [0x42u8; 32]).unwrap());
        let b2_store = Arc::new(CryptoStore::open(&b2_path, [0x43u8; 32]).unwrap());

        let alice = VodozemacPqEngine::open_or_create("fl-alice", a_store.clone()).unwrap();
        let bob_old = VodozemacPqEngine::open_or_create("fl-bob", b1_store.clone()).unwrap();
        let bob_new = VodozemacPqEngine::open_or_create("fl-bob", b2_store.clone()).unwrap();

        let b_old_id = bob_old.local_identity().unwrap();
        let a_id = alice.local_identity().unwrap();

        // Bob old menerbitkan bundle di (epoch=2, serial=3).
        let _ = bob_old.export_signed_bundle("dev-b1", 2).unwrap();
        let _ = bob_old.export_signed_bundle("dev-b1", 2).unwrap();
        let b_old_ep2_s3 = bob_old.export_signed_bundle("dev-b1", 2).unwrap();
        assert_eq!(b_old_ep2_s3.device_epoch, 2);
        assert_eq!(b_old_ep2_s3.serial, 3);

        alice
            .init_outbound_session_for_peer(&b_old_ep2_s3, Some("fl-bob"), false, false)
            .unwrap();

        // Konvergensi sesi sehat Alice <-> Bob lama.
        let env1 = alice
            .encrypt_message("fl-bob", "r1", b"halo pertama")
            .unwrap();
        let pt1 = bob_old
            .decrypt_envelope("m1", "fl-alice", &a_id, &env1)
            .unwrap();
        assert_eq!(pt1, b"halo pertama");
        let reply = bob_old.encrypt_message("fl-alice", "r1", b"balas").unwrap();
        assert_eq!(
            alice
                .decrypt_envelope("m2", "fl-bob", &b_old_id, &reply)
                .unwrap(),
            b"balas"
        );

        // 1. reset_peer_session_unless_identity dengan identitas SAMA tidak mereset sesi sehat.
        let was_reset = alice
            .reset_peer_session_unless_identity("fl-bob", Some(&b_old_id))
            .unwrap();
        assert!(!was_reset);
        let reply2 = bob_old
            .encrypt_message("fl-alice", "r1", b"masih sehat")
            .unwrap();
        assert_eq!(
            alice
                .decrypt_envelope("m3", "fl-bob", &b_old_id, &reply2)
                .unwrap(),
            b"masih sehat"
        );

        // 2. reset_peer_session_unless_identity dengan identitas BERBEDA mereset sesi
        //    tetapi mempertahankan lantai (epoch=2, serial=3).
        let b_new_id = bob_new.local_identity().unwrap();
        let was_reset_changed = alice
            .reset_peer_session_unless_identity("fl-bob", Some(&b_new_id))
            .unwrap();
        assert!(was_reset_changed);
        assert!(alice.load_peer_session("fl-bob").unwrap().is_none());

        // Bundle rollback (epoch=1, serial=1) milik bob_new wajib ditolak!
        let b_new_ep1_s1 = bob_new.export_signed_bundle("dev-b2", 1).unwrap();
        let rollback_err = alice
            .init_outbound_session_for_peer(&b_new_ep1_s1, Some("fl-bob"), true, false)
            .unwrap_err();
        assert!(
            rollback_err.contains("Rollback bundle ditolak"),
            "got: {rollback_err}"
        );

        // Bundle rollback pada inbound PreKey kontak pertama pasca-reset juga wajib ditolak!
        let env_from_new = {
            let a_bundle = alice.export_signed_bundle("dev-a", 1).unwrap();
            bob_new
                .init_outbound_session_for_peer(&a_bundle, Some("fl-alice"), false, false)
                .unwrap();
            bob_new
                .encrypt_message("fl-alice", "r1", b"prekey baru")
                .unwrap()
        };
        let inbound_rb = alice
            .decrypt_envelope_with_strict_context(
                "m4",
                "fl-bob",
                &b_new_id,
                "r1",
                Some(&crate::protocol_v2::pq_layer::PeerVerificationBundle::IdentityOnly(
                    b_new_ep1_s1.to_identity_bundle(),
                )),
                &env_from_new,
            )
            .unwrap_err();
        assert!(
            inbound_rb.contains("Rollback bundle ditolak"),
            "got: {inbound_rb}"
        );

        // Bundle sah dengan epoch >= 2 (epoch=3, serial=1) diterima bersih.
        let b_new_ep3 = bob_new.export_signed_bundle("dev-b2", 3).unwrap();
        let pt_new = alice
            .decrypt_envelope_with_strict_context(
                "m5",
                "fl-bob",
                &b_new_id,
                "r1",
                Some(&crate::protocol_v2::pq_layer::PeerVerificationBundle::IdentityOnly(
                    b_new_ep3.to_identity_bundle(),
                )),
                &env_from_new,
            )
            .unwrap();
        assert_eq!(pt_new, b"prekey baru");

        drop(alice);
        drop(bob_old);
        drop(bob_new);
        drop(a_store);
        drop(b1_store);
        drop(b2_store);
        cleanup_db(&a_path);
        cleanup_db(&b1_path);
        cleanup_db(&b2_path);
    }
}
