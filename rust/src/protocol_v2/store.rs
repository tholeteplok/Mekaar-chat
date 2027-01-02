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
const GROUP_OUR_KEYS_TABLE: TableDefinition<&str, &[u8]> = TableDefinition::new("v2_group_our_keys");
const GROUP_SENDER_STATES_TABLE: TableDefinition<&str, &[u8]> =
    TableDefinition::new("v2_group_sender_states");
const GROUP_SKIPPED_KEYS_TABLE: TableDefinition<&str, &[u8]> =
    TableDefinition::new("v2_group_skipped_keys");
const GROUP_MEMBERS_TABLE: TableDefinition<&str, &[u8]> = TableDefinition::new("v2_group_members");
const GROUP_SKDM_DIST_TABLE: TableDefinition<&str, &[u8]> =
    TableDefinition::new("v2_group_skdm_dist");
const CONSUMED_PREKEYS_TABLE: TableDefinition<&str, &[u8]> =
    TableDefinition::new("v2_consumed_prekeys");
const BUNDLE_FLOORS_TABLE: TableDefinition<&str, &[u8]> =
    TableDefinition::new("v2_bundle_floors");

const ACCOUNTS_NAME: &str = "v2_accounts";
const SESSIONS_NAME: &str = "v2_sessions";
const STAGING_NAME: &str = "v2_staging";
const SELF_KEYS_NAME: &str = "v2_self_keys";
const GROUP_OUR_KEYS_NAME: &str = "v2_group_our_keys";
const GROUP_SENDER_STATES_NAME: &str = "v2_group_sender_states";
const GROUP_SKIPPED_KEYS_NAME: &str = "v2_group_skipped_keys";
const GROUP_MEMBERS_NAME: &str = "v2_group_members";
const GROUP_SKDM_DIST_NAME: &str = "v2_group_skdm_dist";
const CONSUMED_PREKEYS_NAME: &str = "v2_consumed_prekeys";
const BUNDLE_FLOORS_NAME: &str = "v2_bundle_floors";

#[derive(Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub(crate) struct StoredAccountSecrets {
    pub ed25519_seed: [u8; 32],
    pub pq_sk: Vec<u8>,
    #[serde(default)]
    pub previous_pq_sk: Option<Vec<u8>>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct StoredFallbackPrekeyMeta {
    pub key_id: String,
    pub public_key: [u8; 32],
}

#[derive(Serialize, Deserialize)]
pub(crate) struct StoredAccountState {
    pub account_pickle: AccountPickle,
    pub secrets: StoredAccountSecrets,
    pub pq_pk: Vec<u8>,
    pub bundle_serial: u64,
    #[serde(default)]
    pub active_fallback: Option<StoredFallbackPrekeyMeta>,
    #[serde(default)]
    pub fallback_used: bool,
    #[serde(default)]
    pub fallback_rotated_at_ms: i64,
    #[serde(default)]
    pub pending_fallback_publish: bool,
    #[serde(default)]
    pub pending_fallback_key_id: Option<String>,
    #[serde(default)]
    pub previous_fallback_grace_until_ms: i64,
    #[serde(default)]
    pub pq_rotated_at_ms: i64,
    #[serde(default)]
    pub previous_pq_sk_expires_at_ms: i64,
}

fn default_epoch_one() -> u64 {
    1
}

#[derive(Serialize, Deserialize)]
pub(crate) struct RetiredGlareSession {
    pub session_pickle: SessionPickle,
    pub pq_outer_key: [u8; 32],
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct StoredPeerBundleFloor {
    pub max_epoch: u64,
    pub max_serial: u64,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct StoredPeerSession {
    pub session_pickle: SessionPickle,
    pub peer_identity: IdentityPubKeyPair,
    pub initiator: IdentityPubKeyPair,
    pub responder: IdentityPubKeyPair,
    pub pq_state: PqEpochState,
    #[serde(default = "default_epoch_one")]
    pub last_bundle_epoch: u64,
    pub last_bundle_serial: u64,
    #[serde(default)]
    pub retired_glare_session: Option<RetiredGlareSession>,
}

#[derive(Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub(crate) struct StoredOurSenderKeySecrets {
    pub chain_key: [u8; 32],
    pub signing_seed: [u8; 32],
}

#[derive(Serialize, Deserialize)]
pub(crate) struct StoredOurSenderKey {
    pub group_id: String,
    pub key_id: u32,
    pub secrets: StoredOurSenderKeySecrets,
    pub signing_pk: [u8; 32],
    pub counter: u32,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
}

#[derive(Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub(crate) struct StoredSenderChainSecret {
    pub chain_key: [u8; 32],
}

#[derive(Serialize, Deserialize)]
pub(crate) struct StoredSenderState {
    pub group_id: String,
    pub sender_id: String,
    pub key_id: u32,
    pub secret: StoredSenderChainSecret,
    pub signing_pk: [u8; 32],
    pub counter: u32,
    pub updated_at_ms: i64,
}

#[derive(Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub(crate) struct StoredSkippedMessageKeySecret {
    pub message_key: [u8; 32],
}

#[derive(Serialize, Deserialize)]
pub(crate) struct StoredSkippedMessageKey {
    pub group_id: String,
    pub sender_id: String,
    pub key_id: u32,
    pub counter: u32,
    pub secret: StoredSkippedMessageKeySecret,
    pub expires_at_ms: i64,
}

pub(crate) fn group_sender_state_key(group_id: &str, sender_id: &str, key_id: u32) -> String {
    format!("{group_id}:{sender_id}:{key_id}")
}

pub(crate) fn group_skipped_key_id(
    group_id: &str,
    sender_id: &str,
    key_id: u32,
    counter: u32,
) -> String {
    format!("{group_id}:{sender_id}:{key_id}:{counter}")
}

pub(crate) fn group_skdm_dist_key(group_id: &str, key_id: u32) -> String {
    format!("{group_id}:{key_id}")
}

#[derive(Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub(crate) struct StagedPlaintextRecord {
    pub envelope_hash: [u8; 32],
    pub plaintext: Vec<u8>,
}

fn encode_stage_seg(s: &str) -> String {
    s.replace('%', "%25").replace(':', "%3A")
}

pub(crate) fn dm_staging_key(
    account_id: &str,
    peer_user_id: &str,
    room_id: &str,
    message_id: &str,
) -> String {
    format!(
        "dm:{}:{}:{}:{message_id}",
        encode_stage_seg(account_id),
        encode_stage_seg(peer_user_id),
        encode_stage_seg(room_id)
    )
}

pub(crate) fn group_staging_key(
    account_id: &str,
    group_id: &str,
    sender_id: &str,
    message_id: &str,
) -> String {
    format!(
        "grp:{}:{}:{}:{message_id}",
        encode_stage_seg(account_id),
        encode_stage_seg(group_id),
        encode_stage_seg(sender_id)
    )
}

fn ct_eq_32(a: &[u8; 32], b: &[u8; 32]) -> bool {
    let mut diff = 0u8;
    for i in 0..32 {
        diff |= a[i] ^ b[i];
    }
    diff == 0
}

pub(crate) struct CryptoStore {
    db: Database,
    master_key: Zeroizing<[u8; 32]>,
}

impl CryptoStore {
    pub fn matches_master_key(&self, candidate: &[u8; 32]) -> bool {
        ct_eq_32(&self.master_key, candidate)
    }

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
        let _ = txn
            .open_table(GROUP_OUR_KEYS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_group_our_keys: {e}"))?;
        let _ = txn
            .open_table(GROUP_SENDER_STATES_TABLE)
            .map_err(|e| format!("Gagal membuka v2_group_sender_states: {e}"))?;
        let _ = txn
            .open_table(GROUP_SKIPPED_KEYS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_group_skipped_keys: {e}"))?;
        let _ = txn
            .open_table(GROUP_MEMBERS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_group_members: {e}"))?;
        let _ = txn
            .open_table(GROUP_SKDM_DIST_TABLE)
            .map_err(|e| format!("Gagal membuka v2_group_skdm_dist: {e}"))?;
        let _ = txn
            .open_table(CONSUMED_PREKEYS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_consumed_prekeys: {e}"))?;
        let _ = txn
            .open_table(BUNDLE_FLOORS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_bundle_floors: {e}"))?;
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

    pub fn load_bundle_floor(
        &self,
        peer_user_id: &str,
    ) -> Result<Option<StoredPeerBundleFloor>, String> {
        let txn = self
            .db
            .begin_read()
            .map_err(|e| format!("Gagal memulai read transaksi bundle floor: {e}"))?;
        let table = txn
            .open_table(BUNDLE_FLOORS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_bundle_floors: {e}"))?;
        let result = match table
            .get(peer_user_id)
            .map_err(|e| format!("Gagal membaca v2_bundle_floors: {e}"))?
        {
            Some(guard) => Ok(Some(self.decode_json(
                BUNDLE_FLOORS_NAME,
                peer_user_id,
                guard.value(),
            )?)),
            None => Ok(None),
        };
        result
    }

    pub fn record_bundle_floor_monotonic(
        &self,
        peer_user_id: &str,
        epoch: u64,
        serial: u64,
    ) -> Result<StoredPeerBundleFloor, String> {
        let next_epoch = epoch.max(1);
        let next_serial = serial.max(1);
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai tulis bundle floor: {e}"))?;
        let final_floor = {
            let mut table = txn
                .open_table(BUNDLE_FLOORS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_bundle_floors: {e}"))?;
            let current = match table
                .get(peer_user_id)
                .map_err(|e| format!("Gagal membaca v2_bundle_floors: {e}"))?
            {
                Some(guard) => {
                    self.decode_json::<StoredPeerBundleFloor>(
                        BUNDLE_FLOORS_NAME,
                        peer_user_id,
                        guard.value(),
                    )?
                }
                None => StoredPeerBundleFloor {
                    max_epoch: 0,
                    max_serial: 0,
                },
            };
            let candidate = if (next_epoch, next_serial) > (current.max_epoch, current.max_serial) {
                StoredPeerBundleFloor {
                    max_epoch: next_epoch,
                    max_serial: next_serial,
                }
            } else {
                current
            };
            if candidate != current {
                let blob = self.encode_json(BUNDLE_FLOORS_NAME, peer_user_id, &candidate)?;
                table
                    .insert(peer_user_id, blob.as_slice())
                    .map_err(|e| format!("Gagal menulis v2_bundle_floors: {e}"))?;
            }
            candidate
        };
        txn.commit()
            .map_err(|e| format!("Gagal commit bundle floor: {e}"))?;
        Ok(final_floor)
    }

    fn upsert_bundle_floor_in_txn(
        &self,
        txn: &redb::WriteTransaction,
        peer_user_id: &str,
        epoch: u64,
        serial: u64,
    ) -> Result<(), String> {
        let next_epoch = epoch.max(1);
        let next_serial = serial.max(1);
        let mut table = txn
            .open_table(BUNDLE_FLOORS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_bundle_floors: {e}"))?;
        let current = match table
            .get(peer_user_id)
            .map_err(|e| format!("Gagal membaca v2_bundle_floors: {e}"))?
        {
            Some(guard) => self.decode_json::<StoredPeerBundleFloor>(
                BUNDLE_FLOORS_NAME,
                peer_user_id,
                guard.value(),
            )?,
            None => StoredPeerBundleFloor {
                max_epoch: 0,
                max_serial: 0,
            },
        };
        if (next_epoch, next_serial) > (current.max_epoch, current.max_serial) {
            let next = StoredPeerBundleFloor {
                max_epoch: next_epoch,
                max_serial: next_serial,
            };
            let blob = self.encode_json(BUNDLE_FLOORS_NAME, peer_user_id, &next)?;
            table
                .insert(peer_user_id, blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_bundle_floors: {e}"))?;
        }
        Ok(())
    }

    pub fn delete_session(&self, peer_user_id: &str) -> Result<bool, String> {
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai transaksi hapus sesi: {e}"))?;
        let removed = {
            let existing_floor = {
                let sessions = txn
                    .open_table(SESSIONS_TABLE)
                    .map_err(|e| format!("Gagal membuka v2_sessions: {e}"))?;
                let val = sessions
                    .get(peer_user_id)
                    .map_err(|e| format!("Gagal membaca v2_sessions: {e}"))?
                    .and_then(|guard| {
                        self.decode_json::<StoredPeerSession>(
                            SESSIONS_NAME,
                            peer_user_id,
                            guard.value(),
                        )
                        .ok()
                    })
                    .map(|s| (s.last_bundle_epoch, s.last_bundle_serial));
                val
            };
            if let Some((ep, ser)) = existing_floor {
                self.upsert_bundle_floor_in_txn(&txn, peer_user_id, ep, ser)?;
            }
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
            drop(sessions);
            drop(accounts);
            self.upsert_bundle_floor_in_txn(
                &txn,
                peer_user_id,
                session.last_bundle_epoch,
                session.last_bundle_serial,
            )?;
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

    pub fn has_consumed_prekey(&self, prekey_session_id: &str) -> Result<bool, String> {
        let txn = self
            .db
            .begin_read()
            .map_err(|e| format!("Gagal memulai read transaksi consumed prekey: {e}"))?;
        let table = txn
            .open_table(CONSUMED_PREKEYS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_consumed_prekeys: {e}"))?;
        let exists = table
            .get(prekey_session_id)
            .map_err(|e| format!("Gagal membaca v2_consumed_prekeys: {e}"))?
            .is_some();
        Ok(exists)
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
            Some(guard) => {
                let raw = Zeroizing::new(self.open_entry(STAGING_NAME, message_id, guard.value())?);
                if let Ok(rec) = serde_json::from_slice::<StagedPlaintextRecord>(&raw) {
                    Ok(Some(rec.plaintext.clone()))
                } else {
                    Ok(Some(raw.to_vec()))
                }
            }
            None => Ok(None),
        };
        result
    }

    /// R-C4: Membaca plaintext staging ter-namespace dan memverifikasi kecocokan `envelope_hash`.
    pub fn get_staged_plaintext_verified(
        &self,
        stage_key: &str,
        expected_envelope_hash: &[u8; 32],
    ) -> Result<Option<Vec<u8>>, String> {
        let txn = self
            .db
            .begin_read()
            .map_err(|e| format!("Gagal memulai read transaksi staging: {e}"))?;
        let table = txn
            .open_table(STAGING_TABLE)
            .map_err(|e| format!("Gagal membuka v2_staging: {e}"))?;
        let res = match table
            .get(stage_key)
            .map_err(|e| format!("Gagal membaca v2_staging: {e}"))?
        {
            Some(guard) => {
                let rec: StagedPlaintextRecord =
                    self.decode_json(STAGING_NAME, stage_key, guard.value())?;
                if !ct_eq_32(&rec.envelope_hash, expected_envelope_hash) {
                    return Err(
                        "STAGING_ENVELOPE_MISMATCH: Hash amplop tidak cocok dengan staging tersimpan"
                            .to_string(),
                    );
                }
                Ok(Some(rec.plaintext.clone()))
            }
            None => Ok(None),
        };
        res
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
        self.commit_decrypt_and_stage_v2(
            account_id,
            account,
            peer_user_id,
            session,
            message_id,
            None,
            plaintext,
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn commit_decrypt_and_stage_v2(
        &self,
        account_id: &str,
        account: Option<&StoredAccountState>,
        peer_user_id: &str,
        session: Option<&StoredPeerSession>,
        stage_key: &str,
        envelope_hash: Option<[u8; 32]>,
        plaintext: &[u8],
        consumed_prekey_key: Option<&str>,
    ) -> Result<(), String> {
        let acc_blob = match account {
            Some(a) => Some(self.encode_json(ACCOUNTS_NAME, account_id, a)?),
            None => None,
        };
        let sess_blob = match session {
            Some(s) => Some(self.encode_json(SESSIONS_NAME, peer_user_id, s)?),
            None => None,
        };
        let stage_blob = match envelope_hash {
            Some(hash) => {
                let rec = StagedPlaintextRecord {
                    envelope_hash: hash,
                    plaintext: plaintext.to_vec(),
                };
                self.encode_json(STAGING_NAME, stage_key, &rec)?
            }
            None => self.seal_entry(STAGING_NAME, stage_key, plaintext)?,
        };
        let consumed_blob = match consumed_prekey_key {
            Some(pk_key) => Some((pk_key, self.seal_entry(CONSUMED_PREKEYS_NAME, pk_key, &[1u8])?)),
            None => None,
        };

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
                drop(sessions);
                if let Some(s) = session {
                    self.upsert_bundle_floor_in_txn(
                        &txn,
                        peer_user_id,
                        s.last_bundle_epoch,
                        s.last_bundle_serial,
                    )?;
                }
            }
            let mut staging = txn
                .open_table(STAGING_TABLE)
                .map_err(|e| format!("Gagal membuka v2_staging: {e}"))?;
            staging
                .insert(stage_key, stage_blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_staging: {e}"))?;
            if let Some((pk_key, blob)) = &consumed_blob {
                let mut consumed = txn
                    .open_table(CONSUMED_PREKEYS_TABLE)
                    .map_err(|e| format!("Gagal membuka v2_consumed_prekeys: {e}"))?;
                consumed
                    .insert(*pk_key, blob.as_slice())
                    .map_err(|e| format!("Gagal menulis v2_consumed_prekeys: {e}"))?;
            }
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit transaksi staging: {e}"))
    }

    pub fn ack_staged_key(&self, stage_key: &str) -> Result<bool, String> {
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai transaksi ack staging: {e}"))?;
        let removed = {
            let mut staging = txn
                .open_table(STAGING_TABLE)
                .map_err(|e| format!("Gagal membuka v2_staging: {e}"))?;
            let was_present = staging
                .remove(stage_key)
                .map_err(|e| format!("Gagal menghapus v2_staging: {e}"))?
                .is_some();
            was_present
        };
        txn.commit()
            .map_err(|e| format!("Gagal commit ack staging: {e}"))?;
        Ok(removed)
    }

    pub fn list_staged_keys(&self) -> Result<Vec<String>, String> {
        let txn = self
            .db
            .begin_read()
            .map_err(|e| format!("Gagal memulai baca daftar key staging: {e}"))?;
        let table = txn
            .open_table(STAGING_TABLE)
            .map_err(|e| format!("Gagal membuka v2_staging: {e}"))?;
        let mut keys = Vec::new();
        for item in table
            .iter()
            .map_err(|e| format!("Gagal iterasi v2_staging: {e}"))?
        {
            let (k, _) = item.map_err(|e| format!("Gagal baca key staging: {e}"))?;
            keys.push(k.value().to_string());
        }
        keys.sort();
        Ok(keys)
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
            drop(sessions);
            self.upsert_bundle_floor_in_txn(
                &txn,
                peer_user_id,
                session.last_bundle_epoch,
                session.last_bundle_serial,
            )?;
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

    // ── Fase 1A: 5 tabel Sender Keys grup terenkripsi AEAD per-entry ───────

    pub(crate) fn save_our_sender_key(&self, record: &StoredOurSenderKey) -> Result<(), String> {
        let blob = self.encode_json(GROUP_OUR_KEYS_NAME, &record.group_id, record)?;
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai tulis v2_group_our_keys: {e}"))?;
        {
            let mut table = txn
                .open_table(GROUP_OUR_KEYS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_our_keys: {e}"))?;
            table
                .insert(record.group_id.as_str(), blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_group_our_keys: {e}"))?;
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit v2_group_our_keys: {e}"))
    }

    pub(crate) fn load_our_sender_key(
        &self,
        group_id: &str,
    ) -> Result<Option<StoredOurSenderKey>, String> {
        let blob = {
            let txn = self
                .db
                .begin_read()
                .map_err(|e| format!("Gagal memulai baca v2_group_our_keys: {e}"))?;
            let table = txn
                .open_table(GROUP_OUR_KEYS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_our_keys: {e}"))?;
            let val = table
                .get(group_id)
                .map_err(|e| format!("Gagal membaca v2_group_our_keys: {e}"))?
                .map(|v| v.value().to_vec());
            val
        };
        match blob {
            Some(b) => Ok(Some(self.decode_json(GROUP_OUR_KEYS_NAME, group_id, &b)?)),
            None => Ok(None),
        }
    }

    pub(crate) fn delete_our_sender_key(&self, group_id: &str) -> Result<(), String> {
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai hapus v2_group_our_keys: {e}"))?;
        {
            let mut table = txn
                .open_table(GROUP_OUR_KEYS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_our_keys: {e}"))?;
            table
                .remove(group_id)
                .map_err(|e| format!("Gagal menghapus v2_group_our_keys: {e}"))?;
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit hapus v2_group_our_keys: {e}"))
    }

    pub(crate) fn save_group_sender_state(&self, state: &StoredSenderState) -> Result<(), String> {
        let key = group_sender_state_key(&state.group_id, &state.sender_id, state.key_id);
        let blob = self.encode_json(GROUP_SENDER_STATES_NAME, &key, state)?;
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai tulis v2_group_sender_states: {e}"))?;
        {
            let mut table = txn
                .open_table(GROUP_SENDER_STATES_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_sender_states: {e}"))?;
            table
                .insert(key.as_str(), blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_group_sender_states: {e}"))?;
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit v2_group_sender_states: {e}"))
    }

    pub(crate) fn load_group_sender_state(
        &self,
        group_id: &str,
        sender_id: &str,
        key_id: u32,
    ) -> Result<Option<StoredSenderState>, String> {
        let key = group_sender_state_key(group_id, sender_id, key_id);
        let blob = {
            let txn = self
                .db
                .begin_read()
                .map_err(|e| format!("Gagal memulai baca v2_group_sender_states: {e}"))?;
            let table = txn
                .open_table(GROUP_SENDER_STATES_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_sender_states: {e}"))?;
            let val = table
                .get(key.as_str())
                .map_err(|e| format!("Gagal membaca v2_group_sender_states: {e}"))?
                .map(|v| v.value().to_vec());
            val
        };
        match blob {
            Some(b) => Ok(Some(self.decode_json(GROUP_SENDER_STATES_NAME, &key, &b)?)),
            None => Ok(None),
        }
    }

    pub(crate) fn load_group_skipped_key(
        &self,
        group_id: &str,
        sender_id: &str,
        key_id: u32,
        counter: u32,
    ) -> Result<Option<StoredSkippedMessageKey>, String> {
        let key = group_skipped_key_id(group_id, sender_id, key_id, counter);
        let blob = {
            let txn = self
                .db
                .begin_read()
                .map_err(|e| format!("Gagal memulai baca v2_group_skipped_keys: {e}"))?;
            let table = txn
                .open_table(GROUP_SKIPPED_KEYS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_skipped_keys: {e}"))?;
            let val = table
                .get(key.as_str())
                .map_err(|e| format!("Gagal membaca v2_group_skipped_keys: {e}"))?
                .map(|v| v.value().to_vec());
            val
        };
        match blob {
            Some(b) => Ok(Some(self.decode_json(GROUP_SKIPPED_KEYS_NAME, &key, &b)?)),
            None => Ok(None),
        }
    }

    pub(crate) fn count_group_skipped_keys(
        &self,
        group_id: &str,
        sender_id: &str,
        key_id: u32,
    ) -> Result<usize, String> {
        let prefix = format!("{group_id}:{sender_id}:{key_id}:");
        let txn = self
            .db
            .begin_read()
            .map_err(|e| format!("Gagal memulai baca hitung skipped keys: {e}"))?;
        let table = txn
            .open_table(GROUP_SKIPPED_KEYS_TABLE)
            .map_err(|e| format!("Gagal membuka v2_group_skipped_keys: {e}"))?;
        let mut count = 0usize;
        let iter = table
            .iter()
            .map_err(|e| format!("Gagal iterasi v2_group_skipped_keys: {e}"))?;
        for entry in iter {
            let (k, _) = entry.map_err(|e| format!("Gagal membaca entri skipped key: {e}"))?;
            if k.value().starts_with(&prefix) {
                count += 1;
            }
        }
        Ok(count)
    }

    /// Transaksi atomik dekripsi grup + *Two-Phase Staging*:
    /// memperbarui state pengirim, menyimpan `new_skipped`, menghapus `consumed_skipped_key`
    /// (bila ada), dan menulis plaintext terikat hash amplop ke `v2_staging[stage_key]`
    /// dalam 1 transaksi `redb`.
    pub(crate) fn commit_group_decrypt_and_stage(
        &self,
        updated_state: Option<&StoredSenderState>,
        new_skipped: &[StoredSkippedMessageKey],
        consumed_skipped_key: Option<&str>,
        stage_key: &str,
        envelope_hash: [u8; 32],
        plaintext: &[u8],
    ) -> Result<(), String> {
        let state_entry = match updated_state {
            Some(s) => {
                let k = group_sender_state_key(&s.group_id, &s.sender_id, s.key_id);
                let b = self.encode_json(GROUP_SENDER_STATES_NAME, &k, s)?;
                Some((k, b))
            }
            None => None,
        };
        let mut skipped_entries = Vec::with_capacity(new_skipped.len());
        for sk in new_skipped {
            let k = group_skipped_key_id(&sk.group_id, &sk.sender_id, sk.key_id, sk.counter);
            let b = self.encode_json(GROUP_SKIPPED_KEYS_NAME, &k, sk)?;
            skipped_entries.push((k, b));
        }
        let rec = StagedPlaintextRecord {
            envelope_hash,
            plaintext: plaintext.to_vec(),
        };
        let stage_blob = self.encode_json(STAGING_NAME, stage_key, &rec)?;

        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai transaksi staging grup: {e}"))?;
        {
            if let Some((k, b)) = &state_entry {
                let mut states = txn
                    .open_table(GROUP_SENDER_STATES_TABLE)
                    .map_err(|e| format!("Gagal membuka v2_group_sender_states: {e}"))?;
                states
                    .insert(k.as_str(), b.as_slice())
                    .map_err(|e| format!("Gagal menulis v2_group_sender_states: {e}"))?;
            }
            if !skipped_entries.is_empty() || consumed_skipped_key.is_some() {
                let mut skipped = txn
                    .open_table(GROUP_SKIPPED_KEYS_TABLE)
                    .map_err(|e| format!("Gagal membuka v2_group_skipped_keys: {e}"))?;
                if let Some(rm_key) = consumed_skipped_key {
                    skipped
                        .remove(rm_key)
                        .map_err(|e| format!("Gagal menghapus skipped key terpakai: {e}"))?;
                }
                for (k, b) in &skipped_entries {
                    skipped
                        .insert(k.as_str(), b.as_slice())
                        .map_err(|e| format!("Gagal menyimpan skipped key baru: {e}"))?;
                }
            }
            let mut staging = txn
                .open_table(STAGING_TABLE)
                .map_err(|e| format!("Gagal membuka v2_staging: {e}"))?;
            staging
                .insert(stage_key, stage_blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_staging grup: {e}"))?;
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit transaksi staging grup: {e}"))
    }

    pub(crate) fn purge_expired_group_skipped_keys(&self, now_ms: i64) -> Result<usize, String> {
        let entries: Vec<(String, Vec<u8>)> = {
            let txn = self
                .db
                .begin_read()
                .map_err(|e| format!("Gagal memulai baca purge skipped keys: {e}"))?;
            let table = txn
                .open_table(GROUP_SKIPPED_KEYS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_skipped_keys: {e}"))?;
            let mut out = Vec::new();
            let iter = table
                .iter()
                .map_err(|e| format!("Gagal iterasi v2_group_skipped_keys: {e}"))?;
            for item in iter {
                let (k, v) = item.map_err(|e| format!("Gagal membaca skipped key: {e}"))?;
                out.push((k.value().to_string(), v.value().to_vec()));
            }
            out
        };

        let mut to_remove = Vec::new();
        for (k, b) in entries {
            let sk: StoredSkippedMessageKey = self.decode_json(GROUP_SKIPPED_KEYS_NAME, &k, &b)?;
            if sk.expires_at_ms <= now_ms {
                to_remove.push(k);
            }
        }
        if to_remove.is_empty() {
            return Ok(0);
        }

        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai hapus expired skipped keys: {e}"))?;
        {
            let mut table = txn
                .open_table(GROUP_SKIPPED_KEYS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_skipped_keys: {e}"))?;
            for k in &to_remove {
                table
                    .remove(k.as_str())
                    .map_err(|e| format!("Gagal menghapus expired skipped key: {e}"))?;
            }
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit purge expired skipped keys: {e}"))?;
        Ok(to_remove.len())
    }

    pub(crate) fn purge_old_group_sender_states(
        &self,
        group_id: &str,
        sender_id: &str,
        min_key_id_to_keep: u32,
    ) -> Result<(), String> {
        let prefix = format!("{group_id}:{sender_id}:");
        let (old_state_keys, old_skipped_keys): (Vec<String>, Vec<String>) = {
            let txn = self
                .db
                .begin_read()
                .map_err(|e| format!("Gagal memulai baca purge old sender states: {e}"))?;
            let states_table = txn
                .open_table(GROUP_SENDER_STATES_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_sender_states: {e}"))?;
            let mut s_keys = Vec::new();
            for item in states_table
                .iter()
                .map_err(|e| format!("Gagal iterasi sender states: {e}"))?
            {
                let (k, _) = item.map_err(|e| format!("Gagal membaca key state: {e}"))?;
                let ks = k.value();
                if let Some(rest) = ks.strip_prefix(&prefix) {
                    if let Ok(kid) = rest.parse::<u32>() {
                        if kid < min_key_id_to_keep {
                            s_keys.push(ks.to_string());
                        }
                    }
                }
            }

            let skipped_table = txn
                .open_table(GROUP_SKIPPED_KEYS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_skipped_keys: {e}"))?;
            let mut sk_keys = Vec::new();
            for item in skipped_table
                .iter()
                .map_err(|e| format!("Gagal iterasi skipped keys: {e}"))?
            {
                let (k, _) = item.map_err(|e| format!("Gagal membaca key skipped: {e}"))?;
                let ks = k.value();
                if let Some(rest) = ks.strip_prefix(&prefix) {
                    if let Some((kid_str, _)) = rest.split_once(':') {
                        if let Ok(kid) = kid_str.parse::<u32>() {
                            if kid < min_key_id_to_keep {
                                sk_keys.push(ks.to_string());
                            }
                        }
                    }
                }
            }
            (s_keys, sk_keys)
        };

        if old_state_keys.is_empty() && old_skipped_keys.is_empty() {
            return Ok(());
        }

        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai purge old sender states: {e}"))?;
        {
            let mut states_table = txn
                .open_table(GROUP_SENDER_STATES_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_sender_states: {e}"))?;
            for k in &old_state_keys {
                states_table
                    .remove(k.as_str())
                    .map_err(|e| format!("Gagal menghapus sender state lama: {e}"))?;
            }
            let mut skipped_table = txn
                .open_table(GROUP_SKIPPED_KEYS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_skipped_keys: {e}"))?;
            for k in &old_skipped_keys {
                skipped_table
                    .remove(k.as_str())
                    .map_err(|e| format!("Gagal menghapus skipped key lama: {e}"))?;
            }
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit purge old sender states: {e}"))
    }

    pub(crate) fn save_group_members(
        &self,
        group_id: &str,
        member_ids: &[String],
    ) -> Result<(), String> {
        let blob = self.encode_json(GROUP_MEMBERS_NAME, group_id, &member_ids)?;
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai tulis v2_group_members: {e}"))?;
        {
            let mut table = txn
                .open_table(GROUP_MEMBERS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_members: {e}"))?;
            table
                .insert(group_id, blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_group_members: {e}"))?;
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit v2_group_members: {e}"))
    }

    pub(crate) fn load_group_members(
        &self,
        group_id: &str,
    ) -> Result<Option<Vec<String>>, String> {
        let blob = {
            let txn = self
                .db
                .begin_read()
                .map_err(|e| format!("Gagal memulai baca v2_group_members: {e}"))?;
            let table = txn
                .open_table(GROUP_MEMBERS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_members: {e}"))?;
            let val = table
                .get(group_id)
                .map_err(|e| format!("Gagal membaca v2_group_members: {e}"))?
                .map(|v| v.value().to_vec());
            val
        };
        match blob {
            Some(b) => Ok(Some(self.decode_json(GROUP_MEMBERS_NAME, group_id, &b)?)),
            None => Ok(None),
        }
    }

    pub(crate) fn load_group_skdm_distributed(
        &self,
        group_id: &str,
        key_id: u32,
    ) -> Result<Vec<String>, String> {
        let key = group_skdm_dist_key(group_id, key_id);
        let blob = {
            let txn = self
                .db
                .begin_read()
                .map_err(|e| format!("Gagal memulai baca v2_group_skdm_dist: {e}"))?;
            let table = txn
                .open_table(GROUP_SKDM_DIST_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_skdm_dist: {e}"))?;
            let val = table
                .get(key.as_str())
                .map_err(|e| format!("Gagal membaca v2_group_skdm_dist: {e}"))?
                .map(|v| v.value().to_vec());
            val
        };
        match blob {
            Some(b) => Ok(self.decode_json(GROUP_SKDM_DIST_NAME, &key, &b)?),
            None => Ok(Vec::new()),
        }
    }

    pub(crate) fn mark_group_skdm_distributed(
        &self,
        group_id: &str,
        key_id: u32,
        member_ids: &[String],
    ) -> Result<(), String> {
        let mut current = self.load_group_skdm_distributed(group_id, key_id)?;
        for id in member_ids {
            if !current.contains(id) {
                current.push(id.clone());
            }
        }
        current.sort();
        let key = group_skdm_dist_key(group_id, key_id);
        let blob = self.encode_json(GROUP_SKDM_DIST_NAME, &key, &current)?;
        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai tulis v2_group_skdm_dist: {e}"))?;
        {
            let mut table = txn
                .open_table(GROUP_SKDM_DIST_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_skdm_dist: {e}"))?;
            table
                .insert(key.as_str(), blob.as_slice())
                .map_err(|e| format!("Gagal menulis v2_group_skdm_dist: {e}"))?;
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit v2_group_skdm_dist: {e}"))
    }

    pub(crate) fn clear_group_all(&self, group_id: &str) -> Result<(), String> {
        let prefix = format!("{group_id}:");
        let (state_keys, skipped_keys, skdm_keys): (Vec<String>, Vec<String>, Vec<String>) = {
            let txn = self
                .db
                .begin_read()
                .map_err(|e| format!("Gagal memulai baca clear_group_all: {e}"))?;
            let mut st_keys = Vec::new();
            for item in txn
                .open_table(GROUP_SENDER_STATES_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_sender_states: {e}"))?
                .iter()
                .map_err(|e| format!("Gagal iterasi sender states: {e}"))?
            {
                let (k, _) = item.map_err(|e| format!("Gagal baca key state: {e}"))?;
                if k.value().starts_with(&prefix) {
                    st_keys.push(k.value().to_string());
                }
            }
            let mut sk_keys = Vec::new();
            for item in txn
                .open_table(GROUP_SKIPPED_KEYS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_skipped_keys: {e}"))?
                .iter()
                .map_err(|e| format!("Gagal iterasi skipped keys: {e}"))?
            {
                let (k, _) = item.map_err(|e| format!("Gagal baca key skipped: {e}"))?;
                if k.value().starts_with(&prefix) {
                    sk_keys.push(k.value().to_string());
                }
            }
            let mut dist_keys = Vec::new();
            for item in txn
                .open_table(GROUP_SKDM_DIST_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_skdm_dist: {e}"))?
                .iter()
                .map_err(|e| format!("Gagal iterasi skdm dist: {e}"))?
            {
                let (k, _) = item.map_err(|e| format!("Gagal baca key skdm dist: {e}"))?;
                if k.value().starts_with(&prefix) {
                    dist_keys.push(k.value().to_string());
                }
            }
            (st_keys, sk_keys, dist_keys)
        };

        let txn = self
            .db
            .begin_write()
            .map_err(|e| format!("Gagal memulai transaksi clear_group_all: {e}"))?;
        {
            txn.open_table(GROUP_OUR_KEYS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_our_keys: {e}"))?
                .remove(group_id)
                .map_err(|e| format!("Gagal menghapus our sender key: {e}"))?;
            txn.open_table(GROUP_MEMBERS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_members: {e}"))?
                .remove(group_id)
                .map_err(|e| format!("Gagal menghapus group members: {e}"))?;
            let mut states = txn
                .open_table(GROUP_SENDER_STATES_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_sender_states: {e}"))?;
            for k in &state_keys {
                states
                    .remove(k.as_str())
                    .map_err(|e| format!("Gagal menghapus sender state: {e}"))?;
            }
            let mut skipped = txn
                .open_table(GROUP_SKIPPED_KEYS_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_skipped_keys: {e}"))?;
            for k in &skipped_keys {
                skipped
                    .remove(k.as_str())
                    .map_err(|e| format!("Gagal menghapus skipped key: {e}"))?;
            }
            let mut dist = txn
                .open_table(GROUP_SKDM_DIST_TABLE)
                .map_err(|e| format!("Gagal membuka v2_group_skdm_dist: {e}"))?;
            for k in &skdm_keys {
                dist.remove(k.as_str())
                    .map_err(|e| format!("Gagal menghapus skdm dist: {e}"))?;
            }
        }
        txn.commit()
            .map_err(|e| format!("Gagal commit clear_group_all: {e}"))
    }
}
