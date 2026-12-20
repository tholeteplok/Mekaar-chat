//! Modul internal Fase 0 Protokol v2 (PQC + Ratchet, *Thick Rust, Thin Dart*).
//!
//! Belum diekspos ke FFI Dart (`rust/src/api/`) sampai seluruh 7 Gerbang Fase 0
//! dinyatakan lulus.
//! - Fase 0A: uji asap Gerbang 5 (host Windows + Android cross-check).
//! - Fase 0B: prototipe pure Rust Gerbang 1–4 + `proptest` (`pq_layer`, `store`, `engine`).

#![allow(dead_code)]

pub(crate) mod engine;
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

    use super::engine::{ProtocolEngine, VodozemacPqEngine};
    use super::pq_layer::{open_outer, seal_outer, V2EnvelopeHeader};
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

        let bob_bundle = bob.export_signed_bundle("bob-dev-1").unwrap();
        alice.init_outbound_session(&bob_bundle).unwrap();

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
        let a_bundle = alice.export_signed_bundle("a-dev-1").unwrap();
        let b_bundle = bob.export_signed_bundle("b-dev-1").unwrap();

        // Glare: keduanya menginisiasi outbound & mengirim PreKey sebelum pesan lawan tiba.
        alice.init_outbound_session(&b_bundle).unwrap();
        bob.init_outbound_session(&a_bundle).unwrap();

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
        let mut b_bundle = bob.export_signed_bundle("b-dev-1").unwrap();

        // 1. Cross-binding: mutasi X25519 tanpa tanda tangan ulang -> wajib ditolak.
        let orig_x = b_bundle.identity.x25519;
        b_bundle.identity.x25519[0] ^= 0xFF;
        assert!(alice.init_outbound_session(&b_bundle).is_err());
        b_bundle.identity.x25519 = orig_x;

        // 2. Rollback serial bundle -> wajib ditolak sesudah serial lebih tinggi tersimpan.
        let mut b_bundle_v2 = bob.export_signed_bundle("b-dev-1").unwrap();
        assert!(b_bundle_v2.serial > b_bundle.serial);
        alice.init_outbound_session(&b_bundle_v2).unwrap();
        assert!(alice.init_outbound_session(&b_bundle).is_err());
        b_bundle_v2.signature[0] ^= 0x01;
        assert!(alice.init_outbound_session(&b_bundle_v2).is_err());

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

        // Bob membalas pada epoch 2 -> Alice naik ke epoch 2 & menghapus previous_epoch.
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
        assert_eq!(a_pq.previous_epoch, None);

        // Alice mengirim konfirmasi epoch 2 -> Bob juga menghapus previous_epoch (FS PQ).
        let a_ack_ep2 = alice
            .encrypt_message("bob-g3", "room-guardian", b"ack epoch 2")
            .unwrap();
        assert_eq!(
            bob.decrypt_envelope("m-a-ack2", "alice-g3", &a_id, &a_ack_ep2)
                .unwrap(),
            b"ack epoch 2"
        );
        let b_pq = bob.load_peer_session("alice-g3").unwrap().unwrap().pq_state;
        assert_eq!(b_pq.current_epoch, 2);
        assert_eq!(b_pq.previous_epoch, None);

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
        let b_bundle = bob.export_signed_bundle("b-dev-1").unwrap();
        alice.init_outbound_session(&b_bundle).unwrap();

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
        assert!(bob_reopened.ack_message_persisted("msg-crash-1").unwrap());
        assert!(!bob_reopened.ack_message_persisted("msg-crash-1").unwrap());
        assert!(b_store_reopened.get_staged_plaintext("msg-crash-1").unwrap().is_none());

        drop(alice);
        drop(bob_reopened);
        drop(a_store);
        drop(b_store_reopened);
        cleanup_db(&a_path);
        cleanup_db(&b_path);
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
            let b_bundle = bob.export_signed_bundle("b-dev").unwrap();
            alice.init_outbound_session(&b_bundle).unwrap();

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
                    prop_assert!(bob.ack_message_persisted(&msg_id).unwrap());
                } else if idx > 0 {
                    // Bob baru boleh mengirim setelah menerima pesan pertama Alice.
                    if bob.load_peer_session("p-alice").unwrap().is_some() {
                        let env = bob.encrypt_message("p-alice", room, &payload).unwrap();
                        let p1 = alice.decrypt_envelope(&msg_id, "p-bob", &b_id, &env).unwrap();
                        prop_assert_eq!(&p1, &payload);
                        prop_assert!(alice.ack_message_persisted(&msg_id).unwrap());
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
}
