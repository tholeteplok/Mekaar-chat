//! Modul internal Fase 0 Protokol v2 (PQC + Ratchet, *Thick Rust, Thin Dart*).
//!
//! Belum diekspos ke FFI Dart (`rust/src/api/`) sampai seluruh 7 Gerbang Fase 0
//! dinyatakan lulus. Saat ini (Fase 0A) hanya memuat uji asap (*smoke test*)
//! untuk Gerbang 5 (kompilasi host + Android cross-check `vodozemac`,
//! `libcrux-ml-kem`, dan `redb`).

#[cfg(test)]
mod tests {
    use rand::RngCore;
    use redb::{Database, ReadableDatabase, ReadableTable, TableDefinition};
    use vodozemac::olm::{Account, OlmMessage, Session, SessionConfig, SessionPickle};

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
        let db_path = std::env::temp_dir().join(format!(
            "mekaar_v2_gate5_redb_{}.redb",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&db_path);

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
        let _ = std::fs::remove_file(&db_path);
    }
}
