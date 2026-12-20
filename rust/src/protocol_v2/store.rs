//! Store kripto atomik berbasis `redb` (pure Rust, ACID *copy-on-write*)
//! dengan enkripsi `XChaCha20-Poly1305` per-entry.
//!
//! Mendukung:
//! - Gerbang 1: penyimpanan atomik `AccountPickle` + `SessionState` dalam 1 transaksi tulis.
//! - Gerbang 4: *Two-Phase Staging* anti-message-loss (`v2_staging[message_id]`).
//! - D-16 B: `v2_sessions` diindeks per `peer_user_id` (bukan per `room_id`).

use std::path::Path;

use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    XChaCha20Poly1305, XNonce,
};
use rand::RngCore;
use redb::{Database, ReadableDatabase, ReadableTable, TableDefinition};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use vodozemac::olm::{AccountPickle, SessionPickle};
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

use crate::protocol_v2::pq_layer::{IdentityPubKeyPair, PqEpochState};

const ACCOUNTS_TABLE: TableDefinition<&str, &[u8]> = TableDefinition::new("v2_accounts");
const SESSIONS_TABLE: TableDefinition<&str, &[u8]> = TableDefinition::new("v2_sessions");
const STAGING_TABLE: TableDefinition<&str, &[u8]> = TableDefinition::new("v2_staging");
const SELF_KEYS_TABLE: TableDefinition<&str, &[u8]> = TableDefinition::new("v2_self_keys");

const ACCOUNTS_NAME: &str = "v2_accounts";
const SESSIONS_NAME: &str = "v2_sessions";
const STAGING_NAME: &str = "v2_staging";
const SELF_KEYS_NAME: &str = "v2_self_keys";

#[derive(Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub(crate) struct StoredAccountSecrets {
    pub ed25519_seed: [u8; 32],
    pub pq_sk: Vec<u8>,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct StoredAccountState {
    pub account_pickle: AccountPickle,
    pub secrets: StoredAccountSecrets,
    pub pq_pk: Vec<u8>,
    pub bundle_serial: u64,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct StoredPeerSession {
    pub session_pickle: SessionPickle,
    pub peer_identity: IdentityPubKeyPair,
    pub initiator: IdentityPubKeyPair,
    pub responder: IdentityPubKeyPair,
    pub pq_state: PqEpochState,
    pub last_bundle_serial: u64,
}

pub(crate) struct CryptoStore {
    db: Database,
    master_key: Zeroizing<[u8; 32]>,
}

impl CryptoStore {
    pub fn open(path: impl AsRef<Path>, master_key: [u8; 32]) -> Result<Self, String> {
        let db = Database::create(path.as_ref())
            .map_err(|e| format!("Gagal membuka DB kripto redb: {e}"))?;
        let store = Self {
            db,
            master_key: Zeroizing::new(master_key),
        };
        store.ensure_tables()?;
        Ok(store)
    }

    fn ensure_tables(&self) -> Result<(), String> {
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai inisialisasi tabel redb: {e}"))?;
        let _ = txn
            .open_table(ACCOUNTS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_accounts: {e}"))?;
        let _ = txn
            .open_table(SESSIONS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_sessions: {e}"))?;
        let _ = txn
            .open_table(STAGING_TABLE)
            .map_err(|e| format!("Gagal membuka v2_staging: {e}"))?;
        let _ = txn
            .open_table(SELF_KEYS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_self_keys: {e}"))?;
        txn.commit()
            .map_err(|e| format!("Gagal commit tabel redb: {e}"))
    }

    fn seal_entry(&self, table: &str, key: &str, plaintext: &[u8]) -> Result<Vec<u8>, String> {
        let cipher = XChaCha20Poly1305::new(self.master_key.as_ref().into());
        let mut nonce = [0u8; 24];
        rand::thread_rng().fill_bytes(&mut nonce);
        let aad = format!("{table}:{key}");
        let ct = cipher
            .encrypt(
                XNonce::from_slice(&nonce),
                Payload {
                    msg: plaintext,
                    aad: aad.as_bytes(),
                },
            )
            .map_err(|_| "Gagal mengenkripsi entry redb".to_string())?;
        let mut out = Vec::with_capacity(24 + ct.len());
        out.extend_from_slice(&nonce);
        out.extend_from_slice(&ct);
        Ok(out)
    }

    fn open_entry(&self, table: &str, key: &str, blob: &[u8]) -> Result<Vec<u8>, String> {
        if blob.len() < 24 + 16 {
            return Err("Ukuran entry redb terkorupsi".to_string());
        }
        let (nonce, ct) = blob.split_at(24);
        let cipher = XChaCha20Poly1305::new(self.master_key.as_ref().into());
        let aad = format!("{table}:{key}");
        cipher
            .decrypt(
                XNonce::from_slice(nonce),
                Payload {
                    msg: ct,
                    aad: aad.as_bytes(),
                },
            )
            .map_err(|_| "Verifikasi AEAD entry redb gagal".to_string())
    }

    fn encode_json<T: Serialize>(&self, table: &str, key: &str, value: &T) -> Result<Vec<u8>, String> {
        let raw = Zeroizing::new(
            serde_json::to_vec(value).map_err(|e| format!("Serialisasi state gagal: {e}"))?,
        );
        self.seal_entry(table, key, &raw)
    }

    fn decode_json<T: DeserializeOwned>(&self, table: &str, key: &str, blob: &[u8]) -> Result<T, String> {
        let raw = Zeroizing::new(self.open_entry(table, key, blob)?);
        serde_json::from_slice(&raw).map_err(|e| format!("Deserialisasi state gagal: {e}"))
    }

    pub fn save_account(&self, account_id: &str, account: &StoredAccountState) -> Result<(), String> {
        let blob = self.encode_json(ACCOUNTS_NAME, account_id, account)?;
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai transaksi simpan akun: {e}"))?;
        {
            let mut table = txn
                .open_table(ACCOUNTS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_accounts: {e}"))?;
            table
                .insert(account_id, blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_accounts: {e}"))?;
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit simpan akun: {e}"))
    }

    pub fn load_account(&self, account_id: &str) -> Result<Option<StoredAccountState>, String> {
        let txn = self
            .db
            .begin_read()
            .map_err(|e| format!("Gagal memulai read transaksi akun: {e}"))?;
        let table = txn
            .open_table(ACCOUNTS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_accounts: {e}"))?;
        let result = match table
            .get(account_id)
            .map_err(|e| format!("Gagal membaca v2_accounts: {e}"))?
        {
            Some(guard) => Ok(Some(self.decode_json(ACCOUNTS_NAME, account_id, guard.value())?)),
            None => Ok(None),
        };
        result
    }

    pub fn load_session(&self, peer_user_id: &str) -> Result<Option<StoredPeerSession>, String> {
        let txn = self
            .db
            .begin_read()
            .map_err(|e| format!("Gagal memulai read transaksi sesi: {e}"))?;
        let table = txn
            .open_table(SESSIONS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_sessions: {e}"))?;
        let result = match table
            .get(peer_user_id)
            .map_err(|e| format!("Gagal membaca v2_sessions: {e}"))?
        {
            Some(guard) => Ok(Some(self.decode_json(SESSIONS_NAME, peer_user_id, guard.value())?)),
            None => Ok(None),
        };
        result
    }

    #[allow(dead_code)]
    pub fn delete_session(&self, peer_user_id: &str) -> Result<bool, String> {
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai transaksi hapus sesi: {e}"))?;
        let removed = {
            let mut table = txn
                .open_table(SESSIONS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_sessions: {e}"))?;
            let is_some = table
                .remove(peer_user_id)
                .map_err(|e| format!("Gagal menghapus v2_sessions: {e}"))?
                .is_some();
            is_some
        };
        txn.commit()
            .map_err(|e| format!("Gagal commit hapus sesi: {e}"))?;
        Ok(removed)
    }

    /// Gerbang 1: menyimpan `AccountPickle` + `SessionState` dalam 1 transaksi atomik.
    pub fn save_account_and_session(
        &self,
        account_id: &str,
        account: &StoredAccountState,
        peer_user_id: &str,
        session: &StoredPeerSession,
    ) -> Result<(), String> {
        let acc_blob = self.encode_json(ACCOUNTS_NAME, account_id, account)?;
        let sess_blob = self.encode_json(SESSIONS_NAME, peer_user_id, session)?;
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai transaksi atomik akun+sesi: {e}"))?;
        {
            let mut accounts = txn
                .open_table(ACCOUNTS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_accounts: {e}"))?;
            accounts
                .insert(account_id, acc_blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_accounts: {e}"))?;

            let mut sessions = txn
                .open_table(SESSIONS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_sessions: {e}"))?;
            sessions
                .insert(peer_user_id, sess_blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_sessions: {e}"))?;
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit transaksi atomik akun+sesi: {e}"))
    }

    #[cfg(test)]
    pub(crate) fn save_account_and_session_aborted_for_test(
        &self,
        account_id: &str,
        account: &StoredAccountState,
        peer_user_id: &str,
        session: &StoredPeerSession,
    ) -> Result<(), String> {
        let acc_blob = self.encode_json(ACCOUNTS_NAME, account_id, account)?;
        let sess_blob = self.encode_json(SESSIONS_NAME, peer_user_id, session)?;
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai transaksi uji abort: {e}"))?;
        {
            let mut accounts = txn
                .open_table(ACCOUNTS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_accounts: {e}"))?;
            accounts
                .insert(account_id, acc_blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_accounts: {e}"))?;

            let mut sessions = txn
                .open_table(SESSIONS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_sessions: {e}"))?;
            sessions
                .insert(peer_user_id, sess_blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_sessions: {e}"))?;
        }
        // Sengaja drop tanpa commit() untuk membuktikan rollback ACID redb.
        drop(txn);
        Ok(())
    }

    /// Gerbang 4: membaca plaintext dari staging bila pesan sudah didekripsi
    /// tetapi belum di-`ack_message_persisted` oleh Dart.
    pub fn get_staged_plaintext(&self, message_id: &str) -> Result<Option<Vec<u8>>, String> {
        let txn = self
            .db
            .begin_read()
            .map_err(|e| format!("Gagal memulai read transaksi staging: {e}"))?;
        let table = txn
            .open_table(STAGING_TABLE)
            .map_err(|e| format!("Gagal membuka v2_staging: {e}"))?;
        let result = match table
            .get(message_id)
            .map_err(|e| format!("Gagal membaca v2_staging: {e}"))?
        {
            Some(guard) => Ok(Some(self.open_entry(STAGING_NAME, message_id, guard.value())?)),
            None => Ok(None),
        };
        result
    }

    /// Gerbang 4: commit pembaruan ratchet (`v2_sessions` + opsional `v2_accounts`)
    /// **bersamaan** dengan penyimpanan plaintext terenkripsi di `v2_staging[message_id]`
    /// dalam 1 write transaction `redb` tunggal.
    pub fn commit_decrypt_and_stage(
        &self,
        account_id: &str,
        account: Option<&StoredAccountState>,
        peer_user_id: &str,
        session: Option<&StoredPeerSession>,
        message_id: &str,
        plaintext: &[u8],
    ) -> Result<(), String> {
        let acc_blob = match account {
            Some(a) => Some(self.encode_json(ACCOUNTS_NAME, account_id, a)?),
            None => None,
        };
        let sess_blob = match session {
            Some(s) => Some(self.encode_json(SESSIONS_NAME, peer_user_id, s)?),
            None => None,
        };
        let stage_blob = self.seal_entry(STAGING_NAME, message_id, plaintext)?;

        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai transaksi staging: {e}"))?;
        {
            if let Some(blob) = &acc_blob {
                let mut accounts = txn
                    .open_table(ACCOUNTS_TABLE)
                    .map_err(|e| format!("Gagal membuka v2_accounts: {e}"))?;
                accounts
                    .insert(account_id, blob.as_slice())
                    .map_err(|e| format!("Gagal menulis v2_accounts: {e}"))?;
            }
            if let Some(blob) = &sess_blob {
                let mut sessions = txn
                    .open_table(SESSIONS_TABLE)
                    .map_err(|e| format!("Gagal membuka v2_sessions: {e}"))?;
                sessions
                    .insert(peer_user_id, blob.as_slice())
                    .map_err(|e| format!("Gagal menulis v2_sessions: {e}"))?;
            }
            let mut staging = txn
                .open_table(STAGING_TABLE)
                .map_err(|e| format!("Gagal membuka v2_staging: {e}"))?;
            staging
                .insert(message_id, stage_blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_staging: {e}"))?;
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit transaksi staging: {e}"))
    }

    pub fn ack_message_persisted(&self, message_id: &str) -> Result<bool, String> {
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai transaksi ack staging: {e}"))?;
        let removed = {
            let mut staging = txn
                .open_table(STAGING_TABLE)
                .map_err(|e| format!("Gagal membuka v2_staging: {e}"))?;
            let is_some = staging
                .remove(message_id)
                .map_err(|e| format!("Gagal menghapus v2_staging: {e}"))?
                .is_some();
            is_some
        };
        txn.commit()
            .map_err(|e| format!("Gagal commit ack staging: {e}"))?;
        Ok(removed)
    }

    pub(crate) fn save_session(&self, peer_user_id: &str, session: &StoredPeerSession) -> Result<(), String> {
        let blob = self.encode_json(SESSIONS_NAME, peer_user_id, session)?;
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai transaksi simpan sesi: {e}"))?;
        {
            let mut sessions = txn
                .open_table(SESSIONS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_sessions: {e}"))?;
            sessions
                .insert(peer_user_id, blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_sessions: {e}"))?;
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit simpan sesi: {e}"))
    }

    pub fn get_or_create_self_key(&self, user_id: &str) -> Result<Zeroizing<[u8; 32]>, String> {
        let existing_blob = {
            let txn = self
                .db
                .begin_read()
                .map_err(|e| format!("Gagal memulai baca v2_self_keys: {e}"))?;
            let table = txn
                .open_table(SELF_KEYS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_self_keys: {e}"))?;
            let maybe_vec = {
                table
                    .get(user_id)
                    .map_err(|e| format!("Gagal membaca v2_self_keys: {e}"))?
                    .map(|v| v.value().to_vec())
            };
            maybe_vec
        };

        if let Some(blob) = existing_blob {
            let raw = self.open_entry(SELF_KEYS_NAME, user_id, &blob)?;
            let key: [u8; 32] = raw
                .try_into()
                .map_err(|_| "Panjang kunci v2-self tidak valid".to_string())?;
            return Ok(Zeroizing::new(key));
        }

        let mut key = Zeroizing::new([0u8; 32]);
        rand::thread_rng().fill_bytes(key.as_mut());
        let sealed = self.seal_entry(SELF_KEYS_NAME, user_id, key.as_ref())?;

        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai tulis v2_self_keys: {e}"))?;
        {
            let mut table = txn
                .open_table(SELF_KEYS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_self_keys: {e}"))?;
            table
                .insert(user_id, sealed.as_slice())
                .map_err(|e| format!("Gagal menyimpan kunci v2_self_keys: {e}"))?;
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit kunci v2_self_keys: {e}"))?;
        Ok(key)
    }
}
