//! Engine kripto Protokol v2 di balik trait internal `ProtocolEngine`:
//! - `vodozemac` (Olm) untuk FS per pesan & PCS per giliran balas.
//! - `libcrux-ml-kem` (ML-KEM-768) sebagai lapisan *hybrid* terikat transkrip.
//! - Penanganan *glare* deterministik (`local_x25519 < peer_x25519` menang),
//!   mendekripsi pesan *in-flight* pihak kalah sebelum konvergensi (Gerbang 2).
//! - *Two-Phase Staging* idempoten anti-message-loss (Gerbang 4).
//! - Sesi diindeks per `peer_user_id`, `room_id` hanya di AAD (D-16 B).

use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use ed25519_dalek::{SigningKey, VerifyingKey};
use libcrux_ml_kem::mlkem768::{
    self, MlKem768Ciphertext, MlKem768PrivateKey, MlKem768PublicKey,
};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use vodozemac::{
    olm::{Account, OlmMessage, PreKeyMessage, Session, SessionConfig},
    Curve25519PublicKey,
};
use zeroize::{Zeroize, Zeroizing};

use crate::protocol_v2::{
    pq_layer::{
        compute_safety_number, compute_transcript_hash, derive_pq_outer_key, open_outer,
        pack_inner_plaintext, seal_outer, sign_call_sdp_v2, sign_olm_fallback_otk, sign_olm_otk,
        sign_pq_rekey, unpack_and_verify_inner_plaintext, verify_call_sdp_v2, verify_pq_rekey,
        CallSdpV2Payload, IdentityPubKeyPair, PeerVerificationBundle, PendingPqRekey,
        PqEpochState, SignedPrekeyBundle, V2EnvelopeHeader, V2WireEnvelope, MLKEM768_CT_LEN,
        MLKEM768_PK_LEN,
    },
    store::{
        dm_staging_key, CryptoStore, RetiredGlareSession, StoredAccountSecrets,
        StoredAccountState, StoredFallbackPrekeyMeta, StoredPeerSession,
    },
};

/// Satu one-time key Olm yang membawa `key_id` unik dari `vodozemac`
/// beserta tanda tangan `IK_Ed25519` (F-1 & F-2).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct SignedOlmOtk {
    pub key_id: String,
    pub public_key: [u8; 32],
    pub signature: Vec<u8>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct PrekeyRefillBatch {
    pub olm_one_time_keys: Vec<SignedOlmOtk>,
    pub olm_fallback_key: SignedOlmOtk,
    pub pq_pk: Vec<u8>,
    pub total_unpublished_olm_otks: usize,
}

pub(crate) trait ProtocolEngine {
    fn export_signed_bundle(
        &self,
        device_id: &str,
        device_epoch: u64,
    ) -> Result<SignedPrekeyBundle, String>;
    /// Mengembalikan `Ok(true)` jika identitas lawan berubah dibanding sesi sebelumnya (F-8).
    /// Bila `allow_identity_change == false` dan identitas berubah, menolak dengan `PEER_IDENTITY_CHANGED`.
    fn init_outbound_session(
        &self,
        peer_bundle: &SignedPrekeyBundle,
        allow_identity_change: bool,
    ) -> Result<bool, String>;
    fn encrypt_message(
        &self,
        peer_user_id: &str,
        room_id: &str,
        plaintext: &[u8],
    ) -> Result<V2WireEnvelope, String>;
    fn decrypt_envelope(
        &self,
        message_id: &str,
        peer_user_id: &str,
        peer_identity: &IdentityPubKeyPair,
        env: &V2WireEnvelope,
    ) -> Result<Vec<u8>, String>;
    fn ack_message_persisted(
        &self,
        peer_user_id: &str,
        room_id: &str,
        message_id: &str,
    ) -> Result<bool, String>;
    fn initiate_pq_rekey(&self, peer_user_id: &str) -> Result<(), String>;
}

pub(crate) struct VodozemacPqEngine {
    user_id: String,
    store: Arc<CryptoStore>,
}

const FALLBACK_MAX_AGE_MS: i64 = 7 * 24 * 60 * 60 * 1000;
const PQ_IDENTITY_ROTATION_AGE_MS: i64 = 30 * 24 * 60 * 60 * 1000;
const PQ_PREVIOUS_SK_GRACE_MS: i64 = 7 * 24 * 60 * 60 * 1000;

impl VodozemacPqEngine {
    fn now_unix_ms() -> i64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0)
    }

    fn compute_olm_dh(account: &Account, peer_x25519: [u8; 32]) -> Result<Zeroizing<[u8; 32]>, String> {
        let peer_pub = Curve25519PublicKey::from_bytes(peer_x25519);
        let shared = account
            .curve25519_secret_key()
            .diffie_hellman(&peer_pub)
            .ok_or_else(|| "Kunci X25519 peer tidak kontributif (low-order)".to_string())?;
        Ok(Zeroizing::new(*shared.as_bytes()))
    }

    fn compute_envelope_hash(env: &V2WireEnvelope) -> [u8; 32] {
        let mut hasher = Sha256::new();
        hasher.update(env.header.canonical_aad());
        hasher.update(env.nonce);
        hasher.update(&env.ciphertext);
        let digest = hasher.finalize();
        let mut out = [0u8; 32];
        out.copy_from_slice(&digest);
        out
    }

    fn maybe_expire_previous_keys(
        account: &mut Account,
        secrets: &mut StoredAccountSecrets,
        previous_fallback_grace_until_ms: &mut i64,
        previous_pq_sk_expires_at_ms: &mut i64,
        now_ms: i64,
    ) {
        if *previous_fallback_grace_until_ms > 0 && now_ms >= *previous_fallback_grace_until_ms {
            let _ = account.forget_fallback_key();
            *previous_fallback_grace_until_ms = 0;
        }
        if secrets.previous_pq_sk.is_some()
            && *previous_pq_sk_expires_at_ms > 0
            && now_ms >= *previous_pq_sk_expires_at_ms
        {
            if let Some(prev) = secrets.previous_pq_sk.as_mut() {
                prev.zeroize();
            }
            secrets.previous_pq_sk = None;
            *previous_pq_sk_expires_at_ms = 0;
        }
    }

    fn rotate_pq_key_state(acc_state: &mut StoredAccountState, now_ms: i64) {
        let mut kg_rand = [0u8; 64];
        rand::thread_rng().fill_bytes(&mut kg_rand);
        let kp = mlkem768::generate_key_pair(kg_rand);
        kg_rand.zeroize();
        let old_sk = std::mem::replace(&mut acc_state.secrets.pq_sk, kp.private_key().as_slice().to_vec());
        if let Some(mut stale) = acc_state.secrets.previous_pq_sk.take() {
            stale.zeroize();
        }
        acc_state.secrets.previous_pq_sk = Some(old_sk);
        acc_state.previous_pq_sk_expires_at_ms = now_ms.saturating_add(PQ_PREVIOUS_SK_GRACE_MS);
        acc_state.pq_pk = kp.public_key().as_slice().to_vec();
        acc_state.pq_rotated_at_ms = now_ms;
    }

    pub fn rotate_pq_key_at(&self, now_ms: i64) -> Result<(), String> {
        let mut acc_state = self.load_account_state()?;
        let mut account = Account::from_pickle(acc_state.account_pickle);
        Self::maybe_expire_previous_keys(
            &mut account,
            &mut acc_state.secrets,
            &mut acc_state.previous_fallback_grace_until_ms,
            &mut acc_state.previous_pq_sk_expires_at_ms,
            now_ms,
        );
        acc_state.account_pickle = account.pickle();
        Self::rotate_pq_key_state(&mut acc_state, now_ms);
        self.store.save_account(&self.user_id, &acc_state)
    }

    fn ensure_active_fallback(
        account: &mut Account,
        active_fallback: &mut Option<StoredFallbackPrekeyMeta>,
    ) -> Result<StoredFallbackPrekeyMeta, String> {
        if let Some(meta) = active_fallback.as_ref() {
            return Ok(meta.clone());
        }
        if account.fallback_key().is_empty() {
            account.generate_fallback_key();
        }
        let (key_id, pub_key) = account
            .fallback_key()
            .into_iter()
            .next()
            .ok_or_else(|| "Gagal menghasilkan fallback key Olm".to_string())?;
        let meta = StoredFallbackPrekeyMeta {
            key_id: format!("fb:{}", key_id.to_base64()),
            public_key: pub_key.to_bytes(),
        };
        *active_fallback = Some(meta.clone());
        Ok(meta)
    }

    fn has_fresh_unpublished_fallback(
        account: &Account,
        active_fallback: Option<&StoredFallbackPrekeyMeta>,
        pending_fallback_publish: bool,
        pending_fallback_key_id: Option<&str>,
    ) -> bool {
        if !pending_fallback_publish {
            return false;
        }
        let Some((fb_id, fb_pub)) = account.fallback_key().into_iter().next() else {
            return false;
        };
        let expected_key_id = format!("fb:{}", fb_id.to_base64());
        let Some(active) = active_fallback else {
            return false;
        };
        if active.key_id != expected_key_id || active.public_key != fb_pub.to_bytes() {
            return false;
        }
        if let Some(pending_id) = pending_fallback_key_id {
            return pending_id == expected_key_id;
        }
        true
    }

    pub fn open_or_create(user_id: impl Into<String>, store: Arc<CryptoStore>) -> Result<Self, String> {
        Self::open_or_create_at(user_id, store, Self::now_unix_ms())
    }

    pub fn open_or_create_at(
        user_id: impl Into<String>,
        store: Arc<CryptoStore>,
        now_ms: i64,
    ) -> Result<Self, String> {
        let user_id = user_id.into();
        if let Some(mut existing) = store.load_account(&user_id)? {
            if existing.pq_rotated_at_ms <= 0 {
                existing.pq_rotated_at_ms = now_ms;
                store.save_account(&user_id, &existing)?;
            }
        } else {
            let mut account = Account::new();
            account.generate_one_time_keys(10);
            let mut active_fallback = None;
            let _ = Self::ensure_active_fallback(&mut account, &mut active_fallback)?;
            let mut ed_seed = [0u8; 32];
            let mut kg_rand = [0u8; 64];
            let mut rng = rand::thread_rng();
            rng.fill_bytes(&mut ed_seed);
            rng.fill_bytes(&mut kg_rand);
            let kp = mlkem768::generate_key_pair(kg_rand);
            kg_rand.zeroize();

            let pending_fb_id = active_fallback.as_ref().map(|f| f.key_id.clone());
            let state = StoredAccountState {
                account_pickle: account.pickle(),
                secrets: StoredAccountSecrets {
                    ed25519_seed: ed_seed,
                    pq_sk: kp.private_key().as_slice().to_vec(),
                    previous_pq_sk: None,
                },
                pq_pk: kp.public_key().as_slice().to_vec(),
                bundle_serial: 1,
                active_fallback,
                fallback_used: false,
                fallback_rotated_at_ms: now_ms,
                pending_fallback_publish: true,
                pending_fallback_key_id: pending_fb_id,
                previous_fallback_grace_until_ms: 0,
                pq_rotated_at_ms: now_ms,
                previous_pq_sk_expires_at_ms: 0,
            };
            store.save_account(&user_id, &state)?;
        }
        Ok(Self { user_id, store })
    }

    pub fn local_identity(&self) -> Result<IdentityPubKeyPair, String> {
        let state = self.load_account_state()?;
        let ed_sk = SigningKey::from_bytes(&state.secrets.ed25519_seed);
        let account = Account::from_pickle(state.account_pickle);
        Ok(IdentityPubKeyPair {
            x25519: account.curve25519_key().to_bytes(),
            ed25519: ed_sk.verifying_key().to_bytes(),
        })
    }

    pub fn load_peer_session(&self, peer_user_id: &str) -> Result<Option<StoredPeerSession>, String> {
        self.store.load_session(peer_user_id)
    }

    pub fn refill_prekeys(
        &self,
        device_id: &str,
        target_count: usize,
    ) -> Result<PrekeyRefillBatch, String> {
        self.refill_prekeys_at(device_id, target_count, Self::now_unix_ms())
    }

    pub fn refill_prekeys_at(
        &self,
        device_id: &str,
        target_count: usize,
        now_ms: i64,
    ) -> Result<PrekeyRefillBatch, String> {
        let clamped = target_count.clamp(1, 100);
        let mut acc_state = self.load_account_state()?;
        let ed_sk = SigningKey::from_bytes(&acc_state.secrets.ed25519_seed);
        let mut account = Account::from_pickle(acc_state.account_pickle);
        Self::maybe_expire_previous_keys(
            &mut account,
            &mut acc_state.secrets,
            &mut acc_state.previous_fallback_grace_until_ms,
            &mut acc_state.previous_pq_sk_expires_at_ms,
            now_ms,
        );

        if acc_state.pq_rotated_at_ms <= 0 {
            acc_state.pq_rotated_at_ms = now_ms;
        } else if now_ms.saturating_sub(acc_state.pq_rotated_at_ms) >= PQ_IDENTITY_ROTATION_AGE_MS {
            acc_state.account_pickle = account.pickle();
            Self::rotate_pq_key_state(&mut acc_state, now_ms);
            account = Account::from_pickle(acc_state.account_pickle);
        }

        let max_otks = account.max_number_of_one_time_keys();
        let target = clamped.min(max_otks);
        let current = account.one_time_keys().len();
        if current < target {
            account.generate_one_time_keys(target - current);
        }
        let olm_one_time_keys: Vec<SignedOlmOtk> = account
            .one_time_keys()
            .iter()
            .map(|(key_id, pub_key)| {
                let key_id_str = key_id.to_base64();
                let public_key = pub_key.to_bytes();
                let signature =
                    sign_olm_otk(&ed_sk, &self.user_id, device_id, &key_id_str, &public_key);
                SignedOlmOtk {
                    key_id: key_id_str,
                    public_key,
                    signature,
                }
            })
            .collect();
        let should_rotate_fb = acc_state.fallback_used
            || acc_state.fallback_rotated_at_ms <= 0
            || now_ms.saturating_sub(acc_state.fallback_rotated_at_ms) >= FALLBACK_MAX_AGE_MS;
        let fb_meta = if should_rotate_fb
            && !Self::has_fresh_unpublished_fallback(
                &account,
                acc_state.active_fallback.as_ref(),
                acc_state.pending_fallback_publish,
                acc_state.pending_fallback_key_id.as_deref(),
            )
        {
            account.generate_fallback_key();
            acc_state.active_fallback = None;
            let meta = Self::ensure_active_fallback(&mut account, &mut acc_state.active_fallback)?;
            acc_state.pending_fallback_publish = true;
            acc_state.pending_fallback_key_id = Some(meta.key_id.clone());
            meta
        } else if acc_state.active_fallback.is_none() {
            let meta = Self::ensure_active_fallback(&mut account, &mut acc_state.active_fallback)?;
            acc_state.pending_fallback_publish = true;
            acc_state.pending_fallback_key_id = Some(meta.key_id.clone());
            meta
        } else {
            Self::ensure_active_fallback(&mut account, &mut acc_state.active_fallback)?
        };
        let fb_sig = sign_olm_fallback_otk(
            &ed_sk,
            &self.user_id,
            device_id,
            &fb_meta.key_id,
            &fb_meta.public_key,
        );
        let olm_fallback_key = SignedOlmOtk {
            key_id: fb_meta.key_id,
            public_key: fb_meta.public_key,
            signature: fb_sig,
        };
        let total_unpublished_olm_otks = olm_one_time_keys.len();
        let pq_pk = acc_state.pq_pk.clone();
        acc_state.account_pickle = account.pickle();
        self.store.save_account(&self.user_id, &acc_state)?;
        Ok(PrekeyRefillBatch {
            olm_one_time_keys,
            olm_fallback_key,
            pq_pk,
            total_unpublished_olm_otks,
        })
    }

    /// Mengembalikan `true` jika *last-resort fallback key* belum ada, sudah
    /// terpakai pada `PreKeyMessage` masuk, belum pernah tercatat rotasinya (`<= 0`),
    /// atau berusia >= 7 hari.
    pub fn needs_fallback_rotation(&self) -> Result<bool, String> {
        self.needs_fallback_rotation_at(Self::now_unix_ms())
    }

    pub fn needs_fallback_rotation_at(&self, now_ms: i64) -> Result<bool, String> {
        let acc_state = self.load_account_state()?;
        let expired = acc_state.fallback_rotated_at_ms <= 0
            || now_ms.saturating_sub(acc_state.fallback_rotated_at_ms) >= FALLBACK_MAX_AGE_MS;
        Ok(acc_state.active_fallback.is_none() || acc_state.fallback_used || expired)
    }

    /// Merotasi *last-resort fallback key* Olm (vodozemac menyimpan fallback sebelumnya
    /// agar pesan *in-flight* tetap dapat didekripsi selama jendela grace).
    /// Tidak melakukan rotasi ganda selama masih ada fallback baru *unpublished*.
    pub fn rotate_fallback_key(&self, device_id: &str) -> Result<SignedOlmOtk, String> {
        let mut acc_state = self.load_account_state()?;
        let ed_sk = SigningKey::from_bytes(&acc_state.secrets.ed25519_seed);
        let mut account = Account::from_pickle(acc_state.account_pickle);
        let now_ms = Self::now_unix_ms();
        Self::maybe_expire_previous_keys(
            &mut account,
            &mut acc_state.secrets,
            &mut acc_state.previous_fallback_grace_until_ms,
            &mut acc_state.previous_pq_sk_expires_at_ms,
            now_ms,
        );
        let fb_meta = if !Self::has_fresh_unpublished_fallback(
            &account,
            acc_state.active_fallback.as_ref(),
            acc_state.pending_fallback_publish,
            acc_state.pending_fallback_key_id.as_deref(),
        ) {
            account.generate_fallback_key();
            acc_state.active_fallback = None;
            let meta = Self::ensure_active_fallback(&mut account, &mut acc_state.active_fallback)?;
            acc_state.pending_fallback_publish = true;
            acc_state.pending_fallback_key_id = Some(meta.key_id.clone());
            meta
        } else {
            Self::ensure_active_fallback(&mut account, &mut acc_state.active_fallback)?
        };
        let signature = sign_olm_fallback_otk(
            &ed_sk,
            &self.user_id,
            device_id,
            &fb_meta.key_id,
            &fb_meta.public_key,
        );
        acc_state.account_pickle = account.pickle();
        self.store.save_account(&self.user_id, &acc_state)?;
        Ok(SignedOlmOtk {
            key_id: fb_meta.key_id,
            public_key: fb_meta.public_key,
            signature,
        })
    }

    /// Mencatat lantai anti-rollback `(epoch, serial)` secara monotonik.
    pub fn record_peer_bundle_floor(
        &self,
        peer_user_id: &str,
        epoch: u64,
        serial: u64,
    ) -> Result<(), String> {
        if epoch >= 1 && serial >= 1 {
            let _ = self
                .store
                .record_bundle_floor_monotonic(peer_user_id, epoch, serial)?;
        }
        Ok(())
    }

    /// Satu-satunya jalur penghapusan sesi 1:1 peer.
    /// Bila `preserve_if_identity` diberikan dan cocok dengan identitas sesi aktif,
    /// sesi yang sehat dipertahankan tanpa reset dan mengembalikan `Ok(false)`.
    /// Lantai anti-rollback `(last_bundle_epoch, last_bundle_serial)` selalu
    /// dipertahankan melewati reset; `v2_consumed_prekeys` juga tidak dihapus (R-C1).
    pub fn reset_peer_session_unless_identity(
        &self,
        peer_user_id: &str,
        preserve_if_identity: Option<&IdentityPubKeyPair>,
    ) -> Result<bool, String> {
        if let Some(sess) = self.store.load_session(peer_user_id)? {
            let _ = self.store.record_bundle_floor_monotonic(
                peer_user_id,
                sess.last_bundle_epoch,
                sess.last_bundle_serial,
            )?;
            if let Some(expected_id) = preserve_if_identity {
                if &sess.peer_identity == expected_id {
                    return Ok(false);
                }
            }
            self.store.delete_session(peer_user_id)
        } else {
            Ok(false)
        }
    }

    /// Menghapus sesi 1:1 peer lama sesudah pengguna menyetujui perubahan identitas (F-8 3A).
    /// Mendelegasikan ke satu jalur reset [Self::reset_peer_session_unless_identity].
    pub fn reset_peer_session(&self, peer_user_id: &str) -> Result<bool, String> {
        self.reset_peer_session_unless_identity(peer_user_id, None)
    }

    /// Menandai seluruh one-time key Olm yang belum dipublikasikan sebagai sudah
    /// terbit ke server — WAJIB dipanggil hanya sesudah RPC publish sukses (F-2).
    /// Hanya mereset status rotasi fallback bila benar-benar ada fallback baru yang
    /// terotasi dan masih cocok dengan `pending_fallback_key_id` yang belum terpakai.
    pub fn mark_prekeys_published(&self) -> Result<(), String> {
        self.mark_prekeys_published_at(Self::now_unix_ms())
    }

    pub fn mark_prekeys_published_at(&self, now_ms: i64) -> Result<(), String> {
        let mut acc_state = self.load_account_state()?;
        let mut account = Account::from_pickle(acc_state.account_pickle);
        let rotated_fallback_published = Self::has_fresh_unpublished_fallback(
            &account,
            acc_state.active_fallback.as_ref(),
            acc_state.pending_fallback_publish,
            acc_state.pending_fallback_key_id.as_deref(),
        );
        account.mark_keys_as_published();
        if rotated_fallback_published {
            acc_state.fallback_used = false;
            acc_state.fallback_rotated_at_ms = now_ms;
            acc_state.previous_fallback_grace_until_ms =
                now_ms.saturating_add(FALLBACK_MAX_AGE_MS);
            acc_state.pending_fallback_publish = false;
            acc_state.pending_fallback_key_id = None;
        } else {
            acc_state.pending_fallback_publish = false;
            acc_state.pending_fallback_key_id = None;
        }
        Self::maybe_expire_previous_keys(
            &mut account,
            &mut acc_state.secrets,
            &mut acc_state.previous_fallback_grace_until_ms,
            &mut acc_state.previous_pq_sk_expires_at_ms,
            now_ms,
        );
        acc_state.account_pickle = account.pickle();
        self.store.save_account(&self.user_id, &acc_state)
    }

    pub fn sign_call_sdp_v2(&self, payload: &CallSdpV2Payload) -> Result<Vec<u8>, String> {
        if payload.sender_id != self.user_id {
            return Err("sender_id tidak cocok dengan user engine lokal".to_string());
        }
        let acc_state = self.load_account_state()?;
        let ed_sk = SigningKey::from_bytes(&acc_state.secrets.ed25519_seed);
        if payload.identity_ed25519 != ed_sk.verifying_key().to_bytes() {
            return Err("identity_ed25519 tidak cocok dengan identitas engine lokal".to_string());
        }
        sign_call_sdp_v2(&ed_sk, payload)
    }

    pub fn verify_call_sdp_v2(
        payload: &CallSdpV2Payload,
        signature_bytes: &[u8],
    ) -> Result<(), String> {
        verify_call_sdp_v2(payload, signature_bytes)
    }

    pub fn compute_safety_number_with(
        &self,
        peer_identity: &IdentityPubKeyPair,
    ) -> Result<String, String> {
        let local_id = self.local_identity()?;
        Ok(compute_safety_number(&local_id, peer_identity))
    }

    pub fn list_pending_staged_messages(&self) -> Result<Vec<String>, String> {
        self.store.list_staged_keys()
    }

    fn load_account_state(&self) -> Result<StoredAccountState, String> {
        self.store
            .load_account(&self.user_id)?
            .ok_or_else(|| "Akun v2 lokal tidak ditemukan".to_string())
    }

    fn decapsulate_with_bytes(sk_bytes: &[u8], ct_bytes: &[u8]) -> Result<[u8; 32], String> {
        if ct_bytes.len() != MLKEM768_CT_LEN {
            return Err("Panjang ciphertext ML-KEM-768 tidak valid".to_string());
        }
        let sk_arr: [u8; 2400] = sk_bytes
            .try_into()
            .map_err(|_| "Panjang private key ML-KEM-768 tidak valid".to_string())?;
        let ct_arr: [u8; MLKEM768_CT_LEN] = ct_bytes
            .try_into()
            .map_err(|_| "Konversi ciphertext ML-KEM-768 gagal".to_string())?;
        let sk = MlKem768PrivateKey::from(sk_arr);
        let ct = MlKem768Ciphertext::from(ct_arr);
        Ok(mlkem768::decapsulate(&sk, &ct))
    }

    fn open_initial_outer_with_grace(
        acc_state: &StoredAccountState,
        pq_ct: &[u8],
        olm_dh: &[u8; 32],
        transcript: &[u8; 32],
        env: &V2WireEnvelope,
        now_ms: i64,
    ) -> Result<(Zeroizing<[u8; 32]>, Vec<u8>), String> {
        let ss_primary = Self::decapsulate_with_bytes(&acc_state.secrets.pq_sk, pq_ct)?;
        let key_primary = derive_pq_outer_key(&ss_primary, olm_dh, &[0u8; 32], transcript);
        match open_outer(&key_primary, env) {
            Ok(bytes) => Ok((key_primary, bytes)),
            Err(primary_err) => {
                if let Some(prev_sk) = acc_state.secrets.previous_pq_sk.as_deref() {
                    if acc_state.previous_pq_sk_expires_at_ms > 0
                        && now_ms < acc_state.previous_pq_sk_expires_at_ms
                    {
                        let ss_prev = Self::decapsulate_with_bytes(prev_sk, pq_ct)?;
                        let key_prev = derive_pq_outer_key(&ss_prev, olm_dh, &[0u8; 32], transcript);
                        if let Ok(bytes) = open_outer(&key_prev, env) {
                            return Ok((key_prev, bytes));
                        }
                    }
                }
                Err(primary_err)
            }
        }
    }

    fn encapsulate_with_bytes(pk_bytes: &[u8]) -> Result<(Vec<u8>, [u8; 32]), String> {
        if pk_bytes.len() != MLKEM768_PK_LEN {
            return Err("Panjang public key ML-KEM-768 tidak valid".to_string());
        }
        let pk_arr: [u8; MLKEM768_PK_LEN] = pk_bytes
            .try_into()
            .map_err(|_| "Konversi public key ML-KEM-768 gagal".to_string())?;
        let pk = MlKem768PublicKey::from(pk_arr);
        if !mlkem768::validate_public_key(&pk) {
            return Err("Public key ML-KEM-768 tidak lolos validasi".to_string());
        }
        let mut enc_rand = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut enc_rand);
        let (ct, ss) = mlkem768::encapsulate(&pk, enc_rand);
        enc_rand.zeroize();
        Ok((ct.as_slice().to_vec(), ss))
    }

    fn serialize_olm_message(msg: &OlmMessage) -> Result<Vec<u8>, String> {
        serde_json::to_vec(msg).map_err(|e| format!("Serialisasi OlmMessage gagal: {e}"))
    }

    fn deserialize_olm_message(bytes: &[u8]) -> Result<OlmMessage, String> {
        serde_json::from_slice(bytes).map_err(|e| format!("Deserialisasi OlmMessage gagal: {e}"))
    }

    fn decrypt_prekey_message(
        account: &mut Account,
        peer_x25519: [u8; 32],
        prekey_msg: &PreKeyMessage,
    ) -> Result<(Session, Vec<u8>), String> {
        let peer_key = Curve25519PublicKey::from_bytes(peer_x25519);
        let result = account
            .create_inbound_session(SessionConfig::version_1(), peer_key, prekey_msg)
            .map_err(|e| format!("Gagal membuat inbound session Olm: {e}"))?;
        Ok((result.session, result.plaintext))
    }

    fn apply_active_session_pq_bookkeeping(
        pq_state: &mut PqEpochState,
        env: &V2WireEnvelope,
        now_ms: i64,
    ) {
        if env.header.pq_ack_epoch == Some(pq_state.current_epoch) {
            pq_state.ack_outbound_ciphertext(pq_state.current_epoch);
        }
        if env.header.pq_epoch == pq_state.current_epoch {
            if env.header.pq_ct.is_some() {
                pq_state.arm_ack_for_epoch(pq_state.current_epoch);
            }
            pq_state.record_current_epoch_decrypt(now_ms);
        }
    }

    fn handle_incoming_pq_rekey_if_any(
        sess_state: &mut StoredPeerSession,
        peer_user_id: &str,
        local_user_id: &str,
        env: &V2WireEnvelope,
        local_id: &IdentityPubKeyPair,
        olm_dh: &[u8; 32],
        now_ms: i64,
    ) -> Result<(), String> {
        let pk_opt = env.header.pq_ephemeral_pk.as_deref();
        let sig_opt = env.header.pq_ephemeral_sig.as_deref();
        if pk_opt.is_some() != sig_opt.is_some() {
            return Err(
                "PQ_REKEY_MALFORMED: pq_ephemeral_pk dan pq_ephemeral_sig wajib hadir berpasangan"
                    .to_string(),
            );
        }
        let (Some(ephem_pk), Some(ephem_sig)) = (pk_opt, sig_opt) else {
            return Ok(());
        };
        let next_epoch = env
            .header
            .pq_epoch
            .checked_add(1)
            .ok_or_else(|| "Overflow pq_epoch pada tawaran rekey".to_string())?;
        if next_epoch <= sess_state.pq_state.current_epoch {
            return Ok(());
        }
        let expected_next = sess_state
            .pq_state
            .current_epoch
            .checked_add(1)
            .ok_or_else(|| "Overflow current_epoch saat validasi rekey".to_string())?;
        if next_epoch != expected_next {
            return Err(format!(
                "PQ_REKEY_EPOCH_SKIP: Tawaran rekey epoch {next_epoch} melompati epoch {expected_next}"
            ));
        }
        verify_pq_rekey(
            &sess_state.peer_identity.ed25519,
            peer_user_id,
            local_user_id,
            next_epoch,
            ephem_pk,
            ephem_sig,
        )?;
        // R-C2: Tie-breaker deterministik saat glare PQ rekey bersamaan.
        if let Some(pending) = sess_state.pq_state.pending_next_epoch.as_ref() {
            if pending.next_epoch == next_epoch {
                if local_id.x25519 < sess_state.peer_identity.x25519 {
                    return Ok(());
                }
            }
        }
        let (ct, ss) = Self::encapsulate_with_bytes(ephem_pk)?;
        let transcript = compute_transcript_hash(local_id, &sess_state.peer_identity, next_epoch);
        let prev_key = sess_state.pq_state.current_key;
        let new_key = derive_pq_outer_key(&ss, olm_dh, &prev_key, &transcript);
        sess_state
            .pq_state
            .advance_epoch(next_epoch, *new_key, Some(ct), now_ms);
        Ok(())
    }

    pub(crate) fn encrypt_message_at(
        &self,
        peer_user_id: &str,
        room_id: &str,
        plaintext: &[u8],
        now_ms: i64,
    ) -> Result<V2WireEnvelope, String> {
        let mut sess_state = self
            .store
            .load_session(peer_user_id)?
            .ok_or_else(|| format!("Sesi v2 untuk peer {peer_user_id} belum ada"))?;
        sess_state.pq_state.normalize_and_expire_previous(now_ms);
        let mut session = Session::from_pickle(sess_state.session_pickle);
        let olm_is_prekey = !session.has_received_message();

        let (pq_ephemeral_pk, pq_ephemeral_sig) = match &sess_state.pq_state.pending_next_epoch {
            Some(p) => (Some(p.ephemeral_pk.clone()), Some(p.ephemeral_sig.clone())),
            None => (None, None),
        };
        let pq_ack_epoch = sess_state.pq_state.ack_epoch_to_send;

        let header = V2EnvelopeHeader {
            v: 2,
            sender_id: self.user_id.clone(),
            room_id: room_id.to_string(),
            pq_epoch: sess_state.pq_state.current_epoch,
            pq_ct: sess_state.pq_state.outbound_pq_ct.clone(),
            pq_ephemeral_pk,
            pq_ephemeral_sig,
            pq_ack_epoch,
            olm_is_prekey,
        };
        // R-C5: Ikat hash canonical AAD header luar ke dalam plaintext Olm terautentikasi.
        let inner_pt = Zeroizing::new(pack_inner_plaintext(&header, plaintext));
        let olm_msg = session
            .encrypt(inner_pt.as_slice())
            .map_err(|e| format!("Enkripsi Olm gagal: {e}"))?;
        if matches!(olm_msg, OlmMessage::PreKey(_)) != header.olm_is_prekey {
            return Err("Ketidakcocokan status PreKey Olm saat menyegel header v2".to_string());
        }
        let olm_bytes = Self::serialize_olm_message(&olm_msg)?;
        let env = seal_outer(&sess_state.pq_state.current_key, header, &olm_bytes)?;

        sess_state.pq_state.clear_pending_ack();
        sess_state.session_pickle = session.pickle();
        self.store.save_session(peer_user_id, &sess_state)?;
        Ok(env)
    }

    pub(crate) fn decrypt_envelope_with_context(
        &self,
        message_id: &str,
        peer_user_id: &str,
        peer_identity: &IdentityPubKeyPair,
        expected_room_id: Option<&str>,
        peer_bundle: Option<&SignedPrekeyBundle>,
        env: &V2WireEnvelope,
    ) -> Result<Vec<u8>, String> {
        let wrapped = peer_bundle.cloned().map(PeerVerificationBundle::Full);
        self.decrypt_envelope_at_with_bundle(
            message_id,
            peer_user_id,
            peer_identity,
            expected_room_id,
            wrapped.as_ref(),
            false,
            env,
            Self::now_unix_ms(),
        )
    }

    pub(crate) fn decrypt_envelope_with_strict_context(
        &self,
        message_id: &str,
        peer_user_id: &str,
        peer_identity: &IdentityPubKeyPair,
        expected_room_id: &str,
        peer_bundle: Option<&PeerVerificationBundle>,
        env: &V2WireEnvelope,
    ) -> Result<Vec<u8>, String> {
        if expected_room_id.trim().is_empty() {
            return Err("CONTEXT_REQUIRED: expected_room_id kosong".to_string());
        }
        self.decrypt_envelope_at_with_bundle(
            message_id,
            peer_user_id,
            peer_identity,
            Some(expected_room_id),
            peer_bundle,
            true,
            env,
            Self::now_unix_ms(),
        )
    }

    pub(crate) fn decrypt_envelope_at(
        &self,
        message_id: &str,
        peer_user_id: &str,
        peer_identity: &IdentityPubKeyPair,
        env: &V2WireEnvelope,
        now_ms: i64,
    ) -> Result<Vec<u8>, String> {
        self.decrypt_envelope_at_with_bundle(
            message_id,
            peer_user_id,
            peer_identity,
            None,
            None,
            false,
            env,
            now_ms,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn decrypt_envelope_at_with_context(
        &self,
        message_id: &str,
        peer_user_id: &str,
        peer_identity: &IdentityPubKeyPair,
        expected_room_id: Option<&str>,
        peer_bundle: Option<&SignedPrekeyBundle>,
        env: &V2WireEnvelope,
        now_ms: i64,
    ) -> Result<Vec<u8>, String> {
        let wrapped = peer_bundle.cloned().map(PeerVerificationBundle::Full);
        self.decrypt_envelope_at_with_bundle(
            message_id,
            peer_user_id,
            peer_identity,
            expected_room_id,
            wrapped.as_ref(),
            false,
            env,
            now_ms,
        )
    }

    fn mark_fallback_used_if_matched(
        active_fallback: Option<&StoredFallbackPrekeyMeta>,
        fallback_used: &mut bool,
        pending_fallback_publish: &mut bool,
        pending_fallback_key_id: &mut Option<String>,
        prekey_otk_bytes: [u8; 32],
    ) {
        let Some(active_fb) = active_fallback else {
            return;
        };
        if active_fb.public_key != prekey_otk_bytes {
            return;
        }
        *fallback_used = true;
        let matches_pending = pending_fallback_key_id.as_deref() == Some(active_fb.key_id.as_str())
            || (*pending_fallback_publish && pending_fallback_key_id.is_none());
        if matches_pending {
            *pending_fallback_publish = false;
            *pending_fallback_key_id = None;
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn decrypt_envelope_at_with_bundle(
        &self,
        message_id: &str,
        peer_user_id: &str,
        peer_identity: &IdentityPubKeyPair,
        expected_room_id: Option<&str>,
        peer_bundle: Option<&PeerVerificationBundle>,
        require_peer_bundle_on_first_contact: bool,
        env: &V2WireEnvelope,
        now_ms: i64,
    ) -> Result<Vec<u8>, String> {
        // Langkah 1 (R-C3 & R-C4): Verifikasi konteks, pengirim, ruang, & identitas
        // SEBELUM membaca cache staging.
        if env.header.v != 2 {
            return Err(format!("Versi amplop tidak didukung: {}", env.header.v));
        }
        if env.header.sender_id != peer_user_id {
            return Err(format!(
                "SENDER_ID_MISMATCH: header.sender_id ({}) != peer_user_id ({})",
                env.header.sender_id, peer_user_id
            ));
        }
        if env.header.room_id.trim().is_empty() {
            return Err("ROOM_ID_MISMATCH: header.room_id kosong".to_string());
        }
        if let Some(exp_room) = expected_room_id {
            if exp_room.trim().is_empty() {
                return Err("CONTEXT_REQUIRED: expected_room_id kosong".to_string());
            }
            if env.header.room_id != exp_room {
                return Err(format!(
                    "ROOM_ID_MISMATCH: header.room_id ({}) != expected_room_id ({exp_room})",
                    env.header.room_id
                ));
            }
        }
        VerifyingKey::from_bytes(&peer_identity.ed25519)
            .map_err(|e| format!("Kunci Ed25519 peer tidak valid: {e}"))?;

        let mut acc_state = self.load_account_state()?;
        let ed_sk = SigningKey::from_bytes(&acc_state.secrets.ed25519_seed);
        let mut account = Account::from_pickle(acc_state.account_pickle);
        Self::maybe_expire_previous_keys(
            &mut account,
            &mut acc_state.secrets,
            &mut acc_state.previous_fallback_grace_until_ms,
            &mut acc_state.previous_pq_sk_expires_at_ms,
            now_ms,
        );
        let olm_dh = Self::compute_olm_dh(&account, peer_identity.x25519)?;
        let local_id = IdentityPubKeyPair {
            x25519: account.curve25519_key().to_bytes(),
            ed25519: ed_sk.verifying_key().to_bytes(),
        };

        let existing_session = self.store.load_session(peer_user_id)?;
        let mut verified_first_contact_meta: (u64, u64) = (1, 0);
        if let Some(sess) = existing_session.as_ref() {
            if &sess.peer_identity != peer_identity {
                return Err(
                    "PEER_IDENTITY_CHANGED: Identitas lawan tidak cocok dengan sesi aktif"
                        .to_string(),
                );
            }
        } else if let Some(bundle) = peer_bundle {
            let stored_floor = self.store.load_bundle_floor(peer_user_id)?;
            let (min_ep, min_ser) = match stored_floor {
                Some(f) => (f.max_epoch.max(1), f.max_serial.max(1)),
                None => (1, 1),
            };
            let (bundle_id, b_epoch, b_serial) =
                bundle.verify_for_user_with_floor(peer_user_id, min_ep, min_ser)?;
            if bundle_id != peer_identity {
                return Err(
                    "PEER_IDENTITY_BUNDLE_MISMATCH: Identitas peer masuk tidak cocok dengan bundle bertanda tangan"
                        .to_string(),
                );
            }
            verified_first_contact_meta = (b_epoch, b_serial);
        } else if require_peer_bundle_on_first_contact {
            return Err(
                "PEER_BUNDLE_REQUIRED: Dekripsi PreKey kontak pertama wajib menyertakan peer_bundle_json bertanda tangan"
                    .to_string(),
            );
        }

        // Langkah 2 (R-C4): Idempotensi Two-Phase Staging ter-namespace & terikat hash amplop.
        let stage_key = dm_staging_key(&self.user_id, peer_user_id, &env.header.room_id, message_id);
        let env_hash = Self::compute_envelope_hash(env);
        if let Some(staged) = self
            .store
            .get_staged_plaintext_verified(&stage_key, &env_hash)?
        {
            return Ok(staged);
        }

        // Kasus A: Belum ada sesi lokal -> pesan harus berupa PreKey epoch 1.
        if existing_session.is_none() {
            if !env.header.olm_is_prekey || env.header.pq_epoch != 1 {
                return Err(
                    "Pesan pertama sesi v2 wajib berupa PreKey pada PQ epoch 1".to_string(),
                );
            }
            let pq_ct = env
                .header
                .pq_ct
                .as_deref()
                .ok_or_else(|| "Pesan PreKey v2 wajib menyertakan ciphertext ML-KEM".to_string())?;
            let transcript = compute_transcript_hash(peer_identity, &local_id, env.header.pq_epoch);
            acc_state.account_pickle = account.pickle();
            let (pq_key, olm_bytes) = Self::open_initial_outer_with_grace(
                &acc_state,
                pq_ct,
                &olm_dh,
                &transcript,
                env,
                now_ms,
            )?;
            let mut account = Account::from_pickle(acc_state.account_pickle);
            let olm_msg = Self::deserialize_olm_message(&olm_bytes)?;
            let OlmMessage::PreKey(prekey_msg) = olm_msg else {
                return Err("Pesan pertama sesi v2 harus bertipe PreKey".to_string());
            };
            let prekey_id = prekey_msg.session_id();
            if self.store.has_consumed_prekey(&prekey_id)? {
                return Err(
                    "PREKEY_REPLAY_REJECTED: PreKey ini sudah pernah dikonsumsi".to_string(),
                );
            }
            let (session, raw_plaintext) =
                Self::decrypt_prekey_message(&mut account, peer_identity.x25519, &prekey_msg)?;
            let plaintext = unpack_and_verify_inner_plaintext(&env.header, &raw_plaintext)?;
            Self::mark_fallback_used_if_matched(
                acc_state.active_fallback.as_ref(),
                &mut acc_state.fallback_used,
                &mut acc_state.pending_fallback_publish,
                &mut acc_state.pending_fallback_key_id,
                prekey_msg.one_time_key().to_bytes(),
            );
            let mut new_sess = StoredPeerSession {
                session_pickle: session.pickle(),
                peer_identity: peer_identity.clone(),
                initiator: peer_identity.clone(),
                responder: local_id.clone(),
                pq_state: PqEpochState::new_inbound(env.header.pq_epoch, *pq_key),
                last_bundle_epoch: verified_first_contact_meta.0,
                last_bundle_serial: verified_first_contact_meta.1,
                retired_glare_session: None,
            };
            // Tawaran rekey cacat bersifat non-fatal: jangan bunuh pesan terautentikasi sah.
            let _ = Self::handle_incoming_pq_rekey_if_any(
                &mut new_sess,
                peer_user_id,
                &self.user_id,
                env,
                &local_id,
                &olm_dh,
                now_ms,
            );
            acc_state.account_pickle = account.pickle();
            self.store.commit_decrypt_and_stage_v2(
                &self.user_id,
                Some(&acc_state),
                peer_user_id,
                Some(&new_sess),
                &stage_key,
                Some(env_hash),
                &plaintext,
                Some(&prekey_id),
            )?;
            return Ok(plaintext);
        }

        let mut sess_state = existing_session.unwrap();

        // Normalisasi & kedaluwarsakan previous_epoch sebelum pemeriksaan kunci.
        let prev_before = (
            sess_state.pq_state.previous_epoch,
            sess_state.pq_state.previous_epoch_expires_at_ms,
            sess_state.pq_state.previous_epoch_current_messages_remaining,
        );
        sess_state.pq_state.normalize_and_expire_previous(now_ms);
        let prev_after = (
            sess_state.pq_state.previous_epoch,
            sess_state.pq_state.previous_epoch_expires_at_ms,
            sess_state.pq_state.previous_epoch_current_messages_remaining,
        );
        if prev_after != prev_before {
            self.store.save_session(peer_user_id, &sess_state)?;
        }

        // Kasus B (R-C1 & R-C5): Pesan PreKey masuk saat sesi lokal sudah ada.
        // TIDAK ADA fallthrough ke Kasus C dan TIDAK ada OR-chain longgar.
        if env.header.olm_is_prekey {
            let mut active_session = Session::from_pickle(sess_state.session_pickle);
            let active_has_received = active_session.has_received_message();

            // 1a. Coba pada sesi aktif (pengiriman lanjutan dari pengirim yang belum menerima balasan).
            if let Some(outer_key) = sess_state.pq_state.key_for_epoch(env.header.pq_epoch) {
                if let Ok(olm_bytes) = open_outer(&outer_key, env) {
                    let olm_msg = Self::deserialize_olm_message(&olm_bytes)?;
                    if !matches!(olm_msg, OlmMessage::PreKey(_)) {
                        return Err("Ketidakcocokan header olm_is_prekey dengan isi Olm".to_string());
                    }
                    if let Ok(raw_pt) = active_session.decrypt(&olm_msg) {
                        let plaintext = unpack_and_verify_inner_plaintext(&env.header, &raw_pt)?;
                        sess_state.session_pickle = active_session.pickle();
                        Self::apply_active_session_pq_bookkeeping(
                            &mut sess_state.pq_state,
                            env,
                            now_ms,
                        );
                        // Tawaran rekey cacat bersifat non-fatal: jangan bunuh pesan terautentikasi sah.
                        let _ = Self::handle_incoming_pq_rekey_if_any(
                            &mut sess_state,
                            peer_user_id,
                            &self.user_id,
                            env,
                            &local_id,
                            &olm_dh,
                            now_ms,
                        );
                        self.store.commit_decrypt_and_stage_v2(
                            &self.user_id,
                            None,
                            peer_user_id,
                            Some(&sess_state),
                            &stage_key,
                            Some(env_hash),
                            &plaintext,
                            None,
                        )?;
                        return Ok(plaintext);
                    }
                }
            }
            sess_state.session_pickle = active_session.pickle();

            // 1b. Coba cabang retired glare session (tanpa mengubah ack/jendela sesi pemenang).
            if let Some(mut retired) = sess_state.retired_glare_session.take() {
                let mut r_sess = Session::from_pickle(retired.session_pickle);
                let mut decrypted_retired = None;
                if let Ok(olm_bytes) = open_outer(&retired.pq_outer_key, env) {
                    if let Ok(olm_msg @ OlmMessage::PreKey(_)) =
                        Self::deserialize_olm_message(&olm_bytes)
                    {
                        if let Ok(raw_pt) = r_sess.decrypt(&olm_msg) {
                            decrypted_retired =
                                Some(unpack_and_verify_inner_plaintext(&env.header, &raw_pt)?);
                        }
                    }
                }
                retired.session_pickle = r_sess.pickle();
                sess_state.retired_glare_session = Some(retired);
                if let Some(plaintext) = decrypted_retired {
                    self.store.commit_decrypt_and_stage_v2(
                        &self.user_id,
                        None,
                        peer_user_id,
                        Some(&sess_state),
                        &stage_key,
                        Some(env_hash),
                        &plaintext,
                        None,
                    )?;
                    return Ok(plaintext);
                }
            }

            // 1c. Hanya izinkan create_inbound_session bila benar-benar glare inisiasi awal epoch 1.
            let allow_initial_glare = env.header.pq_epoch == 1
                && sess_state.pq_state.current_epoch == 1
                && sess_state.initiator == local_id
                && !active_has_received
                && sess_state.retired_glare_session.is_none();
            if !allow_initial_glare {
                return Err(
                    "PREKEY_REJECTED: Pembuatan sesi inbound PreKey ditolak pasca-konvergensi / epoch > 1"
                        .to_string(),
                );
            }
            let pq_ct = env
                .header
                .pq_ct
                .as_deref()
                .ok_or_else(|| "Glare PreKey wajib menyertakan ciphertext ML-KEM".to_string())?;
            let tx_glare = compute_transcript_hash(peer_identity, &local_id, env.header.pq_epoch);
            acc_state.account_pickle = account.pickle();
            let (key_glare, olm_bytes) = Self::open_initial_outer_with_grace(
                &acc_state,
                pq_ct,
                &olm_dh,
                &tx_glare,
                env,
                now_ms,
            )?;
            let mut account = Account::from_pickle(acc_state.account_pickle);
            let olm_msg = Self::deserialize_olm_message(&olm_bytes)?;
            let OlmMessage::PreKey(prekey_msg) = olm_msg else {
                return Err("Glare PreKey tidak berisi OlmMessage::PreKey".to_string());
            };
            let prekey_id = prekey_msg.session_id();
            if self.store.has_consumed_prekey(&prekey_id)? {
                return Err(
                    "PREKEY_REPLAY_REJECTED: PreKey glare ini sudah pernah dikonsumsi".to_string(),
                );
            }
            let (inbound_sess, raw_pt) =
                Self::decrypt_prekey_message(&mut account, peer_identity.x25519, &prekey_msg)?;
            let plaintext = unpack_and_verify_inner_plaintext(&env.header, &raw_pt)?;
            Self::mark_fallback_used_if_matched(
                acc_state.active_fallback.as_ref(),
                &mut acc_state.fallback_used,
                &mut acc_state.pending_fallback_publish,
                &mut acc_state.pending_fallback_key_id,
                prekey_msg.one_time_key().to_bytes(),
            );
            acc_state.account_pickle = account.pickle();

            // Tie-breaker deterministik: byte IK_X25519 lebih kecil menang.
            let local_wins = local_id.x25519 < peer_identity.x25519;
            if local_wins {
                if let Some(mut old_retired) = sess_state.retired_glare_session.take() {
                    old_retired.pq_outer_key.zeroize();
                }
                sess_state.retired_glare_session = Some(RetiredGlareSession {
                    session_pickle: inbound_sess.pickle(),
                    pq_outer_key: *key_glare,
                });
                self.store.commit_decrypt_and_stage_v2(
                    &self.user_id,
                    Some(&acc_state),
                    peer_user_id,
                    Some(&sess_state),
                    &stage_key,
                    Some(env_hash),
                    &plaintext,
                    Some(&prekey_id),
                )?;
            } else {
                let mut converged = StoredPeerSession {
                    session_pickle: inbound_sess.pickle(),
                    peer_identity: peer_identity.clone(),
                    initiator: peer_identity.clone(),
                    responder: local_id.clone(),
                    pq_state: PqEpochState::new_inbound(env.header.pq_epoch, *key_glare),
                    last_bundle_epoch: sess_state.last_bundle_epoch,
                    last_bundle_serial: sess_state.last_bundle_serial,
                    retired_glare_session: None,
                };
                // Tawaran rekey cacat bersifat non-fatal: jangan bunuh pesan terautentikasi sah.
                let _ = Self::handle_incoming_pq_rekey_if_any(
                    &mut converged,
                    peer_user_id,
                    &self.user_id,
                    env,
                    &local_id,
                    &olm_dh,
                    now_ms,
                );
                self.store.commit_decrypt_and_stage_v2(
                    &self.user_id,
                    Some(&acc_state),
                    peer_user_id,
                    Some(&converged),
                    &stage_key,
                    Some(env_hash),
                    &plaintext,
                    Some(&prekey_id),
                )?;
            }
            return Ok(plaintext);
        }

        // Kasus C: Pesan normal atau pesan pada epoch baru hasil rekey.
        let mut outer_key = sess_state.pq_state.key_for_epoch(env.header.pq_epoch);
        let mut promoted_epoch: Option<(u64, [u8; 32])> = None;

        if outer_key.is_none() {
            if let (Some(pending), Some(pq_ct)) = (
                sess_state.pq_state.pending_next_epoch.as_ref(),
                env.header.pq_ct.as_deref(),
            ) {
                if env.header.pq_epoch == pending.next_epoch {
                    let ss = Self::decapsulate_with_bytes(&pending.ephemeral_sk, pq_ct)?;
                    let transcript =
                        compute_transcript_hash(peer_identity, &local_id, pending.next_epoch);
                    let prev_key = sess_state.pq_state.current_key;
                    let new_key = derive_pq_outer_key(&ss, &olm_dh, &prev_key, &transcript);
                    outer_key = Some(*new_key);
                    promoted_epoch = Some((pending.next_epoch, *new_key));
                }
            }
        }

        let key = outer_key.ok_or_else(|| {
            format!(
                "Kunci PQ epoch {} tidak tersedia di jendela terima ({}, {:?})",
                env.header.pq_epoch,
                sess_state.pq_state.current_epoch,
                sess_state.pq_state.previous_epoch
            )
        })?;
        let olm_bytes = open_outer(&key, env)?;
        let olm_msg = Self::deserialize_olm_message(&olm_bytes)?;
        if matches!(olm_msg, OlmMessage::PreKey(_)) {
            return Err("Ketidakcocokan header olm_is_prekey=false dengan isi PreKey".to_string());
        }
        let mut session = Session::from_pickle(sess_state.session_pickle);
        let raw_pt = session
            .decrypt(&olm_msg)
            .map_err(|e| format!("Dekripsi Olm gagal: {e}"))?;
        let plaintext = unpack_and_verify_inner_plaintext(&env.header, &raw_pt)?;
        sess_state.session_pickle = session.pickle();
        // Lawan telah mengirim pesan normal pada sesi pemenang -> bersihkan retired glare session.
        if let Some(mut r) = sess_state.retired_glare_session.take() {
            r.pq_outer_key.zeroize();
        }

        if let Some((new_ep, new_key)) = promoted_epoch {
            sess_state
                .pq_state
                .advance_epoch(new_ep, new_key, None, now_ms);
        }
        Self::apply_active_session_pq_bookkeeping(&mut sess_state.pq_state, env, now_ms);

        // Proses tawaran rekey berikutnya SETELAH bookkeeping epoch lama/kini selesai.
        // Tawaran rekey cacat bersifat non-fatal: jangan bunuh pesan terautentikasi sah.
        let _ = Self::handle_incoming_pq_rekey_if_any(
            &mut sess_state,
            peer_user_id,
            &self.user_id,
            env,
            &local_id,
            &olm_dh,
            now_ms,
        );
        self.store.commit_decrypt_and_stage_v2(
            &self.user_id,
            None,
            peer_user_id,
            Some(&sess_state),
            &stage_key,
            Some(env_hash),
            &plaintext,
            None,
        )?;
        Ok(plaintext)
    }

    pub(crate) fn init_outbound_session_for_peer(
        &self,
        peer_bundle: &SignedPrekeyBundle,
        expected_peer_user_id: Option<&str>,
        allow_identity_change: bool,
        allow_session_overwrite: bool,
    ) -> Result<bool, String> {
        self.init_outbound_session_for_peer_with_floor(
            peer_bundle,
            expected_peer_user_id,
            allow_identity_change,
            allow_session_overwrite,
            None,
        )
    }

    pub(crate) fn init_outbound_session_for_peer_with_floor(
        &self,
        peer_bundle: &SignedPrekeyBundle,
        expected_peer_user_id: Option<&str>,
        allow_identity_change: bool,
        allow_session_overwrite: bool,
        external_min_floor: Option<(u64, u64)>,
    ) -> Result<bool, String> {
        if let Some(exp) = expected_peer_user_id {
            if exp.trim().is_empty() {
                return Err("CONTEXT_REQUIRED: expected_peer_user_id kosong".to_string());
            }
        }
        let existing_sess = self.store.load_session(&peer_bundle.user_id)?;
        let stored_floor = self.store.load_bundle_floor(&peer_bundle.user_id)?;
        let mut floor = (1u64, 1u64);
        let existing_identity = match &existing_sess {
            Some(s) => {
                let s_floor = (s.last_bundle_epoch.max(1), s.last_bundle_serial.max(1));
                if s_floor > floor {
                    floor = s_floor;
                }
                Some(s.peer_identity.clone())
            }
            None => None,
        };
        if let Some(f) = stored_floor {
            let f_pair = (f.max_epoch.max(1), f.max_serial.max(1));
            if f_pair > floor {
                floor = f_pair;
            }
        }
        if let Some((ep, ser)) = external_min_floor {
            let ext_pair = (ep.max(1), ser.max(1));
            if ext_pair > floor {
                floor = ext_pair;
            }
        }
        let (min_epoch, min_serial) = floor;
        peer_bundle.verify_bundle_for_user(expected_peer_user_id, min_epoch, min_serial)?;
        let identity_changed = existing_identity
            .as_ref()
            .map(|old| old != &peer_bundle.identity)
            .unwrap_or(false);
        if identity_changed && !allow_identity_change {
            return Err(format!(
                "PEER_IDENTITY_CHANGED: Identitas peer {} berubah dan membutuhkan konfirmasi eksplisit",
                peer_bundle.user_id
            ));
        }
        if existing_sess.is_some() && !identity_changed && !allow_session_overwrite {
            return Err(
                "SESSION_ALREADY_EXISTS: Sesi v2 aktif sudah ada untuk peer ini; izin timpa sesi eksplisit diperlukan"
                    .to_string(),
            );
        }

        let mut acc_state = self.load_account_state()?;
        let ed_sk = SigningKey::from_bytes(&acc_state.secrets.ed25519_seed);
        let account = Account::from_pickle(acc_state.account_pickle);
        let olm_dh = Self::compute_olm_dh(&account, peer_bundle.identity.x25519)?;
        let local_id = IdentityPubKeyPair {
            x25519: account.curve25519_key().to_bytes(),
            ed25519: ed_sk.verifying_key().to_bytes(),
        };

        let peer_x25519 = Curve25519PublicKey::from_bytes(peer_bundle.identity.x25519);
        let peer_otk = Curve25519PublicKey::from_bytes(peer_bundle.olm_otk);
        let olm_session = account
            .create_outbound_session(SessionConfig::version_1(), peer_x25519, peer_otk)
            .map_err(|e| format!("Gagal membuat outbound session Olm: {e}"))?;

        let (pq_ct, ss_mlkem) = Self::encapsulate_with_bytes(&peer_bundle.pq_pk)?;
        let initial_epoch = 1u64;
        let transcript = compute_transcript_hash(&local_id, &peer_bundle.identity, initial_epoch);
        let pq_key = derive_pq_outer_key(&ss_mlkem, &olm_dh, &[0u8; 32], &transcript);

        let sess_state = StoredPeerSession {
            session_pickle: olm_session.pickle(),
            peer_identity: peer_bundle.identity.clone(),
            initiator: local_id,
            responder: peer_bundle.identity.clone(),
            pq_state: PqEpochState::new(initial_epoch, *pq_key, Some(pq_ct)),
            last_bundle_epoch: peer_bundle.device_epoch,
            last_bundle_serial: peer_bundle.serial,
            retired_glare_session: None,
        };
        acc_state.account_pickle = account.pickle();
        self.store
            .save_account_and_session(&self.user_id, &acc_state, &peer_bundle.user_id, &sess_state)?;
        Ok(identity_changed)
    }
}

impl ProtocolEngine for VodozemacPqEngine {
    fn export_signed_bundle(
        &self,
        device_id: &str,
        device_epoch: u64,
    ) -> Result<SignedPrekeyBundle, String> {
        let mut acc_state = self.load_account_state()?;
        let ed_sk = SigningKey::from_bytes(&acc_state.secrets.ed25519_seed);
        let pq_pk = acc_state.pq_pk.clone();
        let bundle_serial = acc_state.bundle_serial;
        let mut account = Account::from_pickle(acc_state.account_pickle);
        if account.one_time_keys().is_empty() {
            account.generate_one_time_keys(10);
        }
        let (otk_key_id, otk) = account
            .one_time_keys()
            .iter()
            .next()
            .map(|(k, v)| (k.to_base64(), *v))
            .ok_or_else(|| "Gagal mengambil one-time key Olm".to_string())?;
        let bundle = SignedPrekeyBundle::sign_bundle(
            self.user_id.clone(),
            device_id.to_string(),
            device_epoch,
            2,
            bundle_serial,
            account.curve25519_key().to_bytes(),
            &ed_sk,
            otk_key_id,
            otk.to_bytes(),
            pq_pk,
        )?;
        acc_state.account_pickle = account.pickle();
        acc_state.bundle_serial = acc_state
            .bundle_serial
            .checked_add(1)
            .ok_or_else(|| "Overflow bundle_serial".to_string())?;
        self.store.save_account(&self.user_id, &acc_state)?;
        Ok(bundle)
    }

    fn init_outbound_session(
        &self,
        peer_bundle: &SignedPrekeyBundle,
        allow_identity_change: bool,
    ) -> Result<bool, String> {
        self.init_outbound_session_for_peer(peer_bundle, None, allow_identity_change, false)
    }

    fn encrypt_message(
        &self,
        peer_user_id: &str,
        room_id: &str,
        plaintext: &[u8],
    ) -> Result<V2WireEnvelope, String> {
        self.encrypt_message_at(peer_user_id, room_id, plaintext, Self::now_unix_ms())
    }

    fn decrypt_envelope(
        &self,
        message_id: &str,
        peer_user_id: &str,
        peer_identity: &IdentityPubKeyPair,
        env: &V2WireEnvelope,
    ) -> Result<Vec<u8>, String> {
        self.decrypt_envelope_at(
            message_id,
            peer_user_id,
            peer_identity,
            env,
            Self::now_unix_ms(),
        )
    }

    fn ack_message_persisted(
        &self,
        peer_user_id: &str,
        room_id: &str,
        message_id: &str,
    ) -> Result<bool, String> {
        let stage_key = dm_staging_key(&self.user_id, peer_user_id, room_id, message_id);
        self.store.ack_staged_key(&stage_key)
    }

    fn initiate_pq_rekey(&self, peer_user_id: &str) -> Result<(), String> {
        let mut sess_state = self
            .store
            .load_session(peer_user_id)?
            .ok_or_else(|| format!("Sesi v2 untuk peer {peer_user_id} belum ada"))?;
        let acc_state = self.load_account_state()?;
        let ed_sk = SigningKey::from_bytes(&acc_state.secrets.ed25519_seed);
        let next_epoch = sess_state
            .pq_state
            .current_epoch
            .checked_add(1)
            .ok_or_else(|| "Overflow current_epoch saat initiate_pq_rekey".to_string())?;
        if let Some(pending) = sess_state.pq_state.pending_next_epoch.as_ref() {
            if pending.next_epoch >= next_epoch {
                return Ok(());
            }
        }
        let mut kg_rand = [0u8; 64];
        rand::thread_rng().fill_bytes(&mut kg_rand);
        let kp = mlkem768::generate_key_pair(kg_rand);
        kg_rand.zeroize();
        let ephem_pk = kp.public_key().as_slice().to_vec();
        let ephem_sk = kp.private_key().as_slice().to_vec();
        let ephem_sig = sign_pq_rekey(&ed_sk, &self.user_id, peer_user_id, next_epoch, &ephem_pk);
        sess_state.pq_state.pending_next_epoch = Some(PendingPqRekey {
            next_epoch,
            ephemeral_pk: ephem_pk,
            ephemeral_sk: ephem_sk,
            ephemeral_sig: ephem_sig,
        });
        self.store.save_session(peer_user_id, &sess_state)
    }
}
