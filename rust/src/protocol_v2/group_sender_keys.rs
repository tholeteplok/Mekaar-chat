//! Porting *Sender Keys* grup Mekaar ke pure Rust di atas `redb` (Fase 1A).
//!
//! Menjaga paritas spesifikasi penuh dengan `lib/data/services/group_e2ee_service.dart`:
//! - Cipher: `XChaCha20-Poly1305` (nonce 24 B, Poly1305 tag 16 B).
//! - Ratchet: `HKDF-SHA256` (`mekaar-sk-msg` & `mekaar-sk-next`).
//! - Tanda tangan: `Ed25519` *strict* di atas `canonical_aad:ciphertext_b64`.
//! - Batas keras: `GROUP_MAX_SKIPPED_KEYS = 1000` per `(group_id, sender_id, key_id)`.
//! - Kebijakan rotasi: `5000` pesan atau `30` hari, plus rotasi otomatis saat *membership shrink*.
//! - *Two-Phase Staging*: dekripsi grup commit ratchet + `skipped_keys` + `v2_staging[message_id]`
//!   dalam 1 transaksi `redb` atomik.

use std::collections::BTreeSet;
use std::sync::Arc;

use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine;
use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    XChaCha20Poly1305, XNonce,
};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use hkdf::Hkdf;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

use crate::protocol_v2::store::{
    group_skipped_key_id, group_staging_key, CryptoStore, StoredOurSenderKey,
    StoredOurSenderKeySecrets, StoredSenderChainSecret, StoredSenderState,
    StoredSkippedMessageKey, StoredSkippedMessageKeySecret,
};

pub(crate) const GROUP_MAX_SKIPPED_KEYS: usize = 1000;
pub(crate) const GROUP_ROTATION_MAX_MESSAGES: u32 = 5000;
pub(crate) const GROUP_ROTATION_MAX_DAYS_MS: i64 = 30 * 24 * 60 * 60 * 1000;
pub(crate) const GROUP_SKIPPED_KEY_TTL_MS: i64 = 7 * 24 * 60 * 60 * 1000;

pub(crate) const INFO_MESSAGE_KEY: &[u8] = b"mekaar-sk-msg";
pub(crate) const INFO_CHAIN_NEXT: &[u8] = b"mekaar-sk-next";

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub(crate) struct GroupMessageEnvelope {
    pub v: u8,
    pub gid: String,
    pub sid: String,
    pub kid: u32,
    pub ctr: u32,
    pub nonce: String,
    pub ct: String,
    pub sig: String,
}

impl GroupMessageEnvelope {
    pub fn canonical_aad(&self) -> String {
        format!(
            "MEKAAR_GRP_V1:{}:{}:{}:{}:{}",
            self.gid, self.sid, self.kid, self.ctr, self.nonce
        )
    }

    pub fn signature_payload(&self) -> String {
        format!("{}:{}", self.canonical_aad(), self.ct)
    }
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub(crate) struct SkdmPayload {
    pub group_id: String,
    pub sender_id: String,
    pub key_id: u32,
    pub chain_key: [u8; 32],
    pub signing_pk: [u8; 32],
    pub counter: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct GroupMembershipSyncResult {
    pub rotated: bool,
    pub new_skdm: Option<SkdmPayload>,
    pub removed_members: Vec<String>,
    pub added_members: Vec<String>,
}

fn hkdf_derive(chain_key: &[u8; 32], info: &[u8]) -> Result<Zeroizing<[u8; 32]>, String> {
    let hk = Hkdf::<Sha256>::new(None, chain_key);
    let mut okm = Zeroizing::new([0u8; 32]);
    hk.expand(info, okm.as_mut())
        .map_err(|_| "Gagal menurunkan kunci HKDF Sender Keys".to_string())?;
    Ok(okm)
}

fn ct_eq_32(a: &[u8; 32], b: &[u8; 32]) -> bool {
    let mut diff = 0u8;
    for i in 0..32 {
        diff |= a[i] ^ b[i];
    }
    diff == 0
}

pub(crate) struct GroupSenderKeyEngine {
    local_user_id: String,
    store: Arc<CryptoStore>,
}

impl GroupSenderKeyEngine {
    pub fn new(local_user_id: impl Into<String>, store: Arc<CryptoStore>) -> Self {
        Self {
            local_user_id: local_user_id.into(),
            store,
        }
    }

    pub fn needs_key_rotation(record: &StoredOurSenderKey, now_ms: i64) -> bool {
        if record.counter >= GROUP_ROTATION_MAX_MESSAGES {
            return true;
        }
        now_ms.saturating_sub(record.created_at_ms) >= GROUP_ROTATION_MAX_DAYS_MS
    }

    fn skdm_from_record(&self, record: &StoredOurSenderKey) -> SkdmPayload {
        SkdmPayload {
            group_id: record.group_id.clone(),
            sender_id: self.local_user_id.clone(),
            key_id: record.key_id,
            chain_key: record.secrets.chain_key,
            signing_pk: record.signing_pk,
            counter: record.counter,
        }
    }

    fn generate_record(&self, group_id: &str, key_id: u32, now_ms: i64) -> StoredOurSenderKey {
        let mut chain_key = [0u8; 32];
        let mut signing_seed = [0u8; 32];
        let mut rng = rand::thread_rng();
        rng.fill_bytes(&mut chain_key);
        rng.fill_bytes(&mut signing_seed);
        let signing_key = SigningKey::from_bytes(&signing_seed);
        let signing_pk = signing_key.verifying_key().to_bytes();

        StoredOurSenderKey {
            group_id: group_id.to_string(),
            key_id,
            secrets: StoredOurSenderKeySecrets {
                chain_key,
                signing_seed,
            },
            signing_pk,
            counter: 0,
            created_at_ms: now_ms,
            updated_at_ms: now_ms,
        }
    }

    pub fn ensure_our_sender_key(
        &self,
        group_id: &str,
        now_ms: i64,
    ) -> Result<SkdmPayload, String> {
        if let Some(existing) = self.store.load_our_sender_key(group_id)? {
            if !Self::needs_key_rotation(&existing, now_ms) {
                return Ok(self.skdm_from_record(&existing));
            }
            let next_key_id = existing.key_id.saturating_add(1);
            let rotated = self.generate_record(group_id, next_key_id, now_ms);
            self.store.save_our_sender_key(&rotated)?;
            return Ok(self.skdm_from_record(&rotated));
        }

        let created = self.generate_record(group_id, 1, now_ms);
        self.store.save_our_sender_key(&created)?;
        Ok(self.skdm_from_record(&created))
    }

    pub fn rotate_our_sender_key(
        &self,
        group_id: &str,
        now_ms: i64,
    ) -> Result<SkdmPayload, String> {
        let next_key_id = match self.store.load_our_sender_key(group_id)? {
            Some(existing) => existing.key_id.saturating_add(1),
            None => 1,
        };
        let rotated = self.generate_record(group_id, next_key_id, now_ms);
        self.store.save_our_sender_key(&rotated)?;
        Ok(self.skdm_from_record(&rotated))
    }

    /// Mendaftarkan state sender key anggota lain dari SKDM.
    /// Mengembalikan `Ok(false)` bila SKDM basi/duplikat ditolak oleh *Anti-Rollback Guard*.
    pub fn register_sender_key_state(
        &self,
        skdm: &SkdmPayload,
        now_ms: i64,
    ) -> Result<bool, String> {
        if skdm.key_id == 0 {
            return Err("key_id SKDM tidak valid (harus >= 1)".to_string());
        }
        if let Some(existing) = self.store.load_group_sender_state(
            &skdm.group_id,
            &skdm.sender_id,
            skdm.key_id,
        )? {
            if ct_eq_32(&existing.signing_pk, &skdm.signing_pk) && existing.counter >= skdm.counter
            {
                return Ok(false);
            }
        }

        let state = StoredSenderState {
            group_id: skdm.group_id.clone(),
            sender_id: skdm.sender_id.clone(),
            key_id: skdm.key_id,
            secret: StoredSenderChainSecret {
                chain_key: skdm.chain_key,
            },
            signing_pk: skdm.signing_pk,
            counter: skdm.counter,
            updated_at_ms: now_ms,
        };
        self.store.save_group_sender_state(&state)?;

        if skdm.key_id > 2 {
            self.store.purge_old_group_sender_states(
                &skdm.group_id,
                &skdm.sender_id,
                skdm.key_id - 2,
            )?;
        }
        Ok(true)
    }

    pub fn encrypt_group_message(
        &self,
        group_id: &str,
        plaintext: &[u8],
        now_ms: i64,
    ) -> Result<GroupMessageEnvelope, String> {
        let mut nonce = [0u8; 24];
        rand::thread_rng().fill_bytes(&mut nonce);
        self.encrypt_group_message_with_nonce(group_id, plaintext, now_ms, &nonce)
    }

    pub fn encrypt_group_message_with_nonce(
        &self,
        group_id: &str,
        plaintext: &[u8],
        now_ms: i64,
        nonce: &[u8; 24],
    ) -> Result<GroupMessageEnvelope, String> {
        let mut current = match self.store.load_our_sender_key(group_id)? {
            Some(existing) if !Self::needs_key_rotation(&existing, now_ms) => existing,
            Some(existing) => self.generate_record(group_id, existing.key_id + 1, now_ms),
            None => self.generate_record(group_id, 1, now_ms),
        };

        let msg_key = hkdf_derive(&current.secrets.chain_key, INFO_MESSAGE_KEY)?;
        let next_chain_key = hkdf_derive(&current.secrets.chain_key, INFO_CHAIN_NEXT)?;

        let nonce_b64 = BASE64.encode(nonce);
        let msg_counter = current.counter;
        let key_id = current.key_id;

        let aad = format!(
            "MEKAAR_GRP_V1:{}:{}:{}:{}:{}",
            group_id, self.local_user_id, key_id, msg_counter, nonce_b64
        );
        let cipher = XChaCha20Poly1305::new(msg_key.as_ref().into());
        let ciphertext = cipher
            .encrypt(
                XNonce::from_slice(nonce),
                Payload {
                    msg: plaintext,
                    aad: aad.as_bytes(),
                },
            )
            .map_err(|_| "Gagal mengenkripsi pesan grup Sender Keys".to_string())?;
        let ct_b64 = BASE64.encode(&ciphertext);

        let sig_payload = format!("{aad}:{ct_b64}");
        let signing_key = SigningKey::from_bytes(&current.secrets.signing_seed);
        let signature = signing_key.sign(sig_payload.as_bytes());
        let sig_b64 = BASE64.encode(signature.to_bytes());

        current.secrets.chain_key = *next_chain_key;
        current.counter = msg_counter
            .checked_add(1)
            .ok_or_else(|| "Overflow counter Sender Keys".to_string())?;
        current.updated_at_ms = now_ms;
        self.store.save_our_sender_key(&current)?;

        Ok(GroupMessageEnvelope {
            v: 1,
            gid: group_id.to_string(),
            sid: self.local_user_id.clone(),
            kid: key_id,
            ctr: msg_counter,
            nonce: nonce_b64,
            ct: ct_b64,
            sig: sig_b64,
        })
    }

    fn compute_group_envelope_hash(env: &GroupMessageEnvelope) -> [u8; 32] {
        let mut hasher = Sha256::new();
        hasher.update(b"mekaar-grp-stage-v1");
        hasher.update([env.v]);
        let aad = env.canonical_aad();
        hasher.update((aad.len() as u32).to_be_bytes());
        hasher.update(aad.as_bytes());
        hasher.update((env.ct.len() as u32).to_be_bytes());
        hasher.update(env.ct.as_bytes());
        hasher.update((env.sig.len() as u32).to_be_bytes());
        hasher.update(env.sig.as_bytes());
        let digest = hasher.finalize();
        let mut out = [0u8; 32];
        out.copy_from_slice(&digest);
        out
    }

    pub fn decrypt_group_message(
        &self,
        message_id: &str,
        env: &GroupMessageEnvelope,
        now_ms: i64,
    ) -> Result<Vec<u8>, String> {
        self.decrypt_group_message_with_context(message_id, None, None, env, now_ms)
    }

    pub fn decrypt_group_message_with_context(
        &self,
        message_id: &str,
        expected_group_id: Option<&str>,
        expected_sender_id: Option<&str>,
        env: &GroupMessageEnvelope,
        now_ms: i64,
    ) -> Result<Vec<u8>, String> {
        if env.v != 1 {
            return Err(format!("Versi amplop grup tidak didukung: {}", env.v));
        }
        if env.gid.trim().is_empty() || env.sid.trim().is_empty() {
            return Err("GROUP_ID_MISMATCH: gid atau sid amplop grup kosong".to_string());
        }
        if let Some(exp_gid) = expected_group_id {
            if exp_gid.trim().is_empty() {
                return Err("CONTEXT_REQUIRED: expected_group_id kosong".to_string());
            }
            if env.gid != exp_gid {
                return Err(format!(
                    "GROUP_ID_MISMATCH: env.gid ({}) != expected_group_id ({exp_gid})",
                    env.gid
                ));
            }
        }
        if let Some(exp_sid) = expected_sender_id {
            if exp_sid.trim().is_empty() {
                return Err("CONTEXT_REQUIRED: expected_sender_id kosong".to_string());
            }
            if env.sid != exp_sid {
                return Err(format!(
                    "SENDER_ID_MISMATCH: env.sid ({}) != expected_sender_id ({exp_sid})",
                    env.sid
                ));
            }
        }

        // 1. Muat state sender key pengirim (wajib sudah menerima SKDM).
        let state = self
            .store
            .load_group_sender_state(&env.gid, &env.sid, env.kid)?
            .ok_or_else(|| {
                format!(
                    "State Sender Key tidak ditemukan untuk grup {} pengirim {} keyId {}",
                    env.gid, env.sid, env.kid
                )
            })?;

        // 2. Verifikasi tanda tangan digital Ed25519 SEBELUM membaca cache staging
        //    maupun mutasi ratchet apa pun.
        let sig_bytes = BASE64
            .decode(&env.sig)
            .map_err(|e| format!("Signature grup bukan Base64 valid: {e}"))?;
        let sig_arr: [u8; 64] = sig_bytes
            .try_into()
            .map_err(|_| "Panjang signature Ed25519 grup tidak valid".to_string())?;
        let signature = Signature::from_bytes(&sig_arr);
        let verifying_key = VerifyingKey::from_bytes(&state.signing_pk)
            .map_err(|e| format!("Public key Ed25519 sender tidak valid: {e}"))?;
        verifying_key
            .verify_strict(env.signature_payload().as_bytes(), &signature)
            .map_err(|_| "Verifikasi tanda tangan pesan grup gagal".to_string())?;

        // 3. Idempoten Two-Phase Staging ter-namespace & terikat hash amplop.
        let stage_key = group_staging_key(&self.local_user_id, &env.gid, &env.sid, message_id);
        let env_hash = Self::compute_group_envelope_hash(env);
        if let Some(staged) = self
            .store
            .get_staged_plaintext_verified(&stage_key, &env_hash)?
        {
            return Ok(staged);
        }

        // 4. Decode nonce & ciphertext.
        let nonce_bytes = BASE64
            .decode(&env.nonce)
            .map_err(|e| format!("Nonce grup bukan Base64 valid: {e}"))?;
        if nonce_bytes.len() != 24 {
            return Err("Panjang nonce grup harus 24 byte".to_string());
        }
        let ct_bytes = BASE64
            .decode(&env.ct)
            .map_err(|e| format!("Ciphertext grup bukan Base64 valid: {e}"))?;
        let aad = env.canonical_aad();

        // Kasus A: pesan out-of-order (counter lebih kecil dari state.counter).
        if env.ctr < state.counter {
            let skipped_id = group_skipped_key_id(&env.gid, &env.sid, env.kid, env.ctr);
            let skipped = self
                .store
                .load_group_skipped_key(&env.gid, &env.sid, env.kid, env.ctr)?
                .ok_or_else(|| {
                    format!(
                        "Replay atau skipped key hilang untuk {}:{} keyId {} ctr {}",
                        env.gid, env.sid, env.kid, env.ctr
                    )
                })?;

            let cipher = XChaCha20Poly1305::new(skipped.secret.message_key.as_ref().into());
            let plaintext = cipher
                .decrypt(
                    XNonce::from_slice(&nonce_bytes),
                    Payload {
                        msg: &ct_bytes,
                        aad: aad.as_bytes(),
                    },
                )
                .map_err(|_| "Dekripsi AEAD pesan grup (skipped key) gagal".to_string())?;

            // Konsumsi skipped key + stage plaintext secara atomik.
            self.store.commit_group_decrypt_and_stage(
                None,
                &[],
                Some(&skipped_id),
                &stage_key,
                env_hash,
                &plaintext,
            )?;
            return Ok(plaintext);
        }

        // Kasus B: counter >= state.counter.
        let skip_count = (env.ctr - state.counter) as usize;
        let existing_skipped =
            self.store
                .count_group_skipped_keys(&env.gid, &env.sid, env.kid)?;
        if existing_skipped.saturating_add(skip_count) > GROUP_MAX_SKIPPED_KEYS {
            return Err(format!(
                "Batas keras MAX_SKIPPED_KEYS ({GROUP_MAX_SKIPPED_KEYS}) terlampaui"
            ));
        }

        let mut working_chain = Zeroizing::new(state.secret.chain_key);
        let mut new_skipped = Vec::with_capacity(skip_count);
        let expires_at_ms = now_ms.saturating_add(GROUP_SKIPPED_KEY_TTL_MS);

        for c in state.counter..env.ctr {
            let mk = hkdf_derive(&working_chain, INFO_MESSAGE_KEY)?;
            let next_ck = hkdf_derive(&working_chain, INFO_CHAIN_NEXT)?;
            new_skipped.push(StoredSkippedMessageKey {
                group_id: env.gid.clone(),
                sender_id: env.sid.clone(),
                key_id: env.kid,
                counter: c,
                secret: StoredSkippedMessageKeySecret { message_key: *mk },
                expires_at_ms,
            });
            *working_chain = *next_ck;
        }

        let msg_key = hkdf_derive(&working_chain, INFO_MESSAGE_KEY)?;
        let next_chain_key = hkdf_derive(&working_chain, INFO_CHAIN_NEXT)?;

        let cipher = XChaCha20Poly1305::new(msg_key.as_ref().into());
        let plaintext = cipher
            .decrypt(
                XNonce::from_slice(&nonce_bytes),
                Payload {
                    msg: &ct_bytes,
                    aad: aad.as_bytes(),
                },
            )
            .map_err(|_| "Dekripsi AEAD pesan grup gagal".to_string())?;

        let updated_state = StoredSenderState {
            group_id: state.group_id,
            sender_id: state.sender_id,
            key_id: state.key_id,
            secret: StoredSenderChainSecret {
                chain_key: *next_chain_key,
            },
            signing_pk: state.signing_pk,
            counter: env
                .ctr
                .checked_add(1)
                .ok_or_else(|| "Overflow counter penerima Sender Keys".to_string())?,
            updated_at_ms: now_ms,
        };

        self.store.commit_group_decrypt_and_stage(
            Some(&updated_state),
            &new_skipped,
            None,
            &stage_key,
            env_hash,
            &plaintext,
        )?;
        Ok(plaintext)
    }

    pub fn ack_message_persisted(
        &self,
        group_id: &str,
        sender_id: &str,
        message_id: &str,
    ) -> Result<bool, String> {
        let stage_key = group_staging_key(&self.local_user_id, group_id, sender_id, message_id);
        self.store.ack_staged_key(&stage_key)
    }

    /// Sinkronisasi keanggotaan grup: mendeteksi *membership shrink* (anggota keluar/di-kick)
    /// dan otomatis merotasi Sender Key kita agar anggota lama tidak bisa membaca pesan baru.
    pub fn sync_group_members(
        &self,
        group_id: &str,
        current_members: &[String],
        now_ms: i64,
    ) -> Result<GroupMembershipSyncResult, String> {
        let current_set: BTreeSet<String> = current_members.iter().cloned().collect();
        let current_sorted: Vec<String> = current_set.iter().cloned().collect();

        let previous_set: BTreeSet<String> = self
            .store
            .load_group_members(group_id)?
            .unwrap_or_default()
            .into_iter()
            .collect();

        let removed_members: Vec<String> =
            previous_set.difference(&current_set).cloned().collect();
        let added_members: Vec<String> = current_set.difference(&previous_set).cloned().collect();

        let (rotated, new_skdm) = if !removed_members.is_empty() {
            let skdm = self.rotate_our_sender_key(group_id, now_ms)?;
            (true, Some(skdm))
        } else {
            (false, None)
        };

        self.store.save_group_members(group_id, &current_sorted)?;

        Ok(GroupMembershipSyncResult {
            rotated,
            new_skdm,
            removed_members,
            added_members,
        })
    }

    pub fn mark_skdm_distributed(
        &self,
        group_id: &str,
        key_id: u32,
        member_ids: &[String],
    ) -> Result<(), String> {
        self.store
            .mark_group_skdm_distributed(group_id, key_id, member_ids)
    }

    pub fn pending_skdm_recipients(
        &self,
        group_id: &str,
        key_id: u32,
        current_members: &[String],
    ) -> Result<Vec<String>, String> {
        let distributed: BTreeSet<String> = self
            .store
            .load_group_skdm_distributed(group_id, key_id)?
            .into_iter()
            .collect();
        Ok(current_members
            .iter()
            .filter(|id| *id != &self.local_user_id && !distributed.contains(*id))
            .cloned()
            .collect())
    }

    pub fn clear_group(&self, group_id: &str) -> Result<(), String> {
        self.store.clear_group_all(group_id)
    }
}
