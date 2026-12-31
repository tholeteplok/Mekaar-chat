//! Lapisan *Hybrid* PQ (`libcrux-ml-kem` ML-KEM-768) + *Transcript Binding* +
//! AEAD luar (`XChaCha20-Poly1305`) dengan `room_id` di AAD (D-16 B).

use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    XChaCha20Poly1305, XNonce,
};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use hkdf::Hkdf;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use zeroize::{Zeroize, Zeroizing};

pub(crate) const BUNDLE_DOMAIN: &[u8] = b"mekaar-v2-bundle-v1";
pub(crate) const OTK_DOMAIN: &[u8] = b"mekaar-v2-otk-sig-v1";
pub(crate) const FALLBACK_OTK_DOMAIN: &[u8] = b"mekaar-v2-fallback-otk-sig-v1";
pub(crate) const TRANSCRIPT_DOMAIN: &[u8] = b"mekaar-v2-transcript-v1";
pub(crate) const PQ_OUTER_INFO: &[u8] = b"mekaar-v2-pq-outer";
pub(crate) const PQ_REKEY_SIG_DOMAIN: &[u8] = b"mekaar-v2-pq-rekey-v1";
pub(crate) const AAD_DOMAIN: &[u8] = b"mekaar-v2-aad-v1";
pub(crate) const CALL_SDP_V2_DOMAIN: &[u8] = b"mekaar-v2-call-sdp-v2";
pub(crate) const CALL_SDP_V2_VERSION: u8 = 2;
pub(crate) const CALL_SDP_MAX_FINGERPRINTS: usize = 16;
pub(crate) const CALL_SDP_MAX_ID_CHARS: usize = 128;
pub(crate) const SAFETY_NUMBER_DOMAIN: &[u8] = b"mekaar-v2-safety-number-v1";

pub(crate) const MLKEM768_PK_LEN: usize = 1184;
pub(crate) const MLKEM768_CT_LEN: usize = 1088;

/// Batas jumlah pesan epoch kini yang masih menyimpan `previous_epoch` / `previous_key`
/// agar pesan *in-flight* dari epoch lama tetap dapat didekripsi (F-6).
pub(crate) const PQ_PREVIOUS_EPOCH_MAX_CURRENT_MESSAGES: u32 = 32;
/// Batas waktu maksimum penyimpanan `previous_epoch` / `previous_key` (7 hari, F-6).
pub(crate) const PQ_PREVIOUS_EPOCH_TTL_MS: i64 = 7 * 24 * 60 * 60 * 1000;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct IdentityPubKeyPair {
    pub x25519: [u8; 32],
    pub ed25519: [u8; 32],
}

fn default_device_epoch() -> u64 {
    1
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct SignedPrekeyBundle {
    pub user_id: String,
    pub device_id: String,
    #[serde(default = "default_device_epoch")]
    pub device_epoch: u64,
    pub bundle_version: u32,
    pub serial: u64,
    pub identity: IdentityPubKeyPair,
    #[serde(default)]
    pub olm_otk_key_id: String,
    pub olm_otk: [u8; 32],
    #[serde(default)]
    pub olm_otk_signature: Vec<u8>,
    #[serde(default)]
    pub olm_otk_is_fallback: bool,
    pub pq_pk: Vec<u8>,
    pub signature: Vec<u8>,
}

pub(crate) fn canonical_otk_sign_bytes_with_domain(
    domain: &[u8],
    user_id: &str,
    device_id: &str,
    key_id: &str,
    olm_otk: &[u8; 32],
) -> Vec<u8> {
    let mut buf = Vec::with_capacity(
        domain.len() + user_id.len() + device_id.len() + key_id.len() + 32 + 12,
    );
    buf.extend_from_slice(domain);
    push_len_prefixed(&mut buf, user_id.as_bytes());
    push_len_prefixed(&mut buf, device_id.as_bytes());
    push_len_prefixed(&mut buf, key_id.as_bytes());
    buf.extend_from_slice(olm_otk);
    buf
}

pub(crate) fn sign_olm_otk(
    ed_signing_key: &SigningKey,
    user_id: &str,
    device_id: &str,
    key_id: &str,
    olm_otk: &[u8; 32],
) -> Vec<u8> {
    let msg =
        canonical_otk_sign_bytes_with_domain(OTK_DOMAIN, user_id, device_id, key_id, olm_otk);
    ed_signing_key.sign(&msg).to_bytes().to_vec()
}

pub(crate) fn sign_olm_fallback_otk(
    ed_signing_key: &SigningKey,
    user_id: &str,
    device_id: &str,
    key_id: &str,
    olm_otk: &[u8; 32],
) -> Vec<u8> {
    let msg = canonical_otk_sign_bytes_with_domain(
        FALLBACK_OTK_DOMAIN,
        user_id,
        device_id,
        key_id,
        olm_otk,
    );
    ed_signing_key.sign(&msg).to_bytes().to_vec()
}

fn verify_olm_otk_with_domain(
    domain: &[u8],
    err_label: &str,
    ed_pub: &[u8; 32],
    user_id: &str,
    device_id: &str,
    key_id: &str,
    olm_otk: &[u8; 32],
    signature: &[u8],
) -> Result<(), String> {
    if key_id.trim().is_empty() {
        return Err("key_id OTK Olm kosong".to_string());
    }
    if signature.len() != 64 {
        return Err("Panjang tanda tangan OTK Olm tidak valid".to_string());
    }
    let verifying_key = VerifyingKey::from_bytes(ed_pub)
        .map_err(|e| format!("Kunci Ed25519 verifikasi OTK tidak valid: {e}"))?;
    let sig_bytes: [u8; 64] = signature
        .try_into()
        .map_err(|_| "Konversi tanda tangan OTK Olm gagal".to_string())?;
    let sig = Signature::from_bytes(&sig_bytes);
    let msg = canonical_otk_sign_bytes_with_domain(domain, user_id, device_id, key_id, olm_otk);
    verifying_key
        .verify_strict(&msg, &sig)
        .map_err(|_| err_label.to_string())
}

pub(crate) fn verify_olm_otk(
    ed_pub: &[u8; 32],
    user_id: &str,
    device_id: &str,
    key_id: &str,
    olm_otk: &[u8; 32],
    signature: &[u8],
) -> Result<(), String> {
    verify_olm_otk_with_domain(
        OTK_DOMAIN,
        "Tanda tangan OTK Olm tidak valid",
        ed_pub,
        user_id,
        device_id,
        key_id,
        olm_otk,
        signature,
    )
}

pub(crate) fn verify_olm_fallback_otk(
    ed_pub: &[u8; 32],
    user_id: &str,
    device_id: &str,
    key_id: &str,
    olm_otk: &[u8; 32],
    signature: &[u8],
) -> Result<(), String> {
    verify_olm_otk_with_domain(
        FALLBACK_OTK_DOMAIN,
        "Tanda tangan fallback OTK Olm tidak valid",
        ed_pub,
        user_id,
        device_id,
        key_id,
        olm_otk,
        signature,
    )
}

/// Bundle identitas panggilan *strict* tanpa `serde(default)` sehingga field
/// yang hilang atau bertipe salah selalu ditolak bersih.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct StrictSignedIdentityBundle {
    pub user_id: String,
    pub device_id: String,
    pub device_epoch: u64,
    pub bundle_version: u32,
    pub serial: u64,
    pub identity: IdentityPubKeyPair,
    pub pq_pk: Vec<u8>,
    pub signature: Vec<u8>,
}

impl StrictSignedIdentityBundle {
    pub fn verify_strict(
        &self,
        expected_user_id: &str,
        min_expected_epoch: u64,
        min_expected_serial: u64,
    ) -> Result<(), String> {
        if expected_user_id.trim().is_empty() {
            return Err("CONTEXT_REQUIRED: expected_user_id kosong".to_string());
        }
        if self.bundle_version != 2 {
            return Err(format!(
                "Versi bundle tidak didukung: {} (wajib 2)",
                self.bundle_version
            ));
        }
        if self.user_id.trim().is_empty() || self.device_id.trim().is_empty() {
            return Err("user_id atau device_id bundle kosong".to_string());
        }
        if self.user_id != expected_user_id {
            return Err(format!(
                "user_id bundle ({}) tidak cocok dengan peer yang diharapkan ({})",
                self.user_id, expected_user_id
            ));
        }
        if self.device_epoch < 1 || self.serial < 1 {
            return Err("device_epoch dan serial bundle wajib >= 1".to_string());
        }
        if (self.device_epoch, self.serial) < (min_expected_epoch, min_expected_serial) {
            return Err(format!(
                "Rollback bundle ditolak: (epoch={}, serial={}) < ({}, {})",
                self.device_epoch, self.serial, min_expected_epoch, min_expected_serial
            ));
        }
        if self.pq_pk.len() != MLKEM768_PK_LEN {
            return Err("Panjang ML-KEM-768 pubkey pada bundle tidak valid".to_string());
        }
        let pk_arr: [u8; MLKEM768_PK_LEN] = self
            .pq_pk
            .as_slice()
            .try_into()
            .map_err(|_| "Konversi ML-KEM-768 pubkey bundle gagal".to_string())?;
        let mlkem_pk = libcrux_ml_kem::mlkem768::MlKem768PublicKey::from(pk_arr);
        if !libcrux_ml_kem::mlkem768::validate_public_key(&mlkem_pk) {
            return Err("Public key ML-KEM-768 pada bundle tidak lolos validasi".to_string());
        }
        if self.signature.len() != 64 {
            return Err("Panjang tanda tangan bundle tidak valid".to_string());
        }
        let verifying_key = VerifyingKey::from_bytes(&self.identity.ed25519)
            .map_err(|e| format!("Kunci Ed25519 bundle tidak valid: {e}"))?;
        let sig_bytes: [u8; 64] = self
            .signature
            .as_slice()
            .try_into()
            .map_err(|_| "Konversi tanda tangan bundle gagal".to_string())?;
        let signature = Signature::from_bytes(&sig_bytes);
        let msg = SignedPrekeyBundle::canonical_sign_bytes(
            &self.user_id,
            &self.device_id,
            self.device_epoch,
            self.bundle_version,
            self.serial,
            &self.identity,
            &self.pq_pk,
        );
        verifying_key
            .verify_strict(&msg, &signature)
            .map_err(|_| "Tanda tangan bundle identitas tidak valid".to_string())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct SignedIdentityBundle {
    pub user_id: String,
    pub device_id: String,
    #[serde(default = "default_device_epoch")]
    pub device_epoch: u64,
    pub bundle_version: u32,
    pub serial: u64,
    pub identity: IdentityPubKeyPair,
    pub pq_pk: Vec<u8>,
    pub signature: Vec<u8>,
}

impl SignedIdentityBundle {
    pub fn verify_identity_for_user(
        &self,
        expected_user_id: Option<&str>,
        min_expected_epoch: u64,
        min_expected_serial: u64,
    ) -> Result<(), String> {
        if self.bundle_version != 2 {
            return Err(format!(
                "Versi bundle tidak didukung: {} (wajib 2)",
                self.bundle_version
            ));
        }
        if self.user_id.trim().is_empty() || self.device_id.trim().is_empty() {
            return Err("user_id atau device_id bundle kosong".to_string());
        }
        if let Some(expected) = expected_user_id {
            if expected.trim().is_empty() {
                return Err("CONTEXT_REQUIRED: expected_user_id kosong".to_string());
            }
            if self.user_id != expected {
                return Err(format!(
                    "user_id bundle ({}) tidak cocok dengan peer yang diharapkan ({})",
                    self.user_id, expected
                ));
            }
        }
        if self.device_epoch < 1 || self.serial < 1 {
            return Err("device_epoch dan serial bundle wajib >= 1".to_string());
        }
        if (self.device_epoch, self.serial) < (min_expected_epoch, min_expected_serial) {
            return Err(format!(
                "Rollback bundle ditolak: (epoch={}, serial={}) < ({}, {})",
                self.device_epoch, self.serial, min_expected_epoch, min_expected_serial
            ));
        }
        if self.pq_pk.len() != MLKEM768_PK_LEN {
            return Err("Panjang ML-KEM-768 pubkey pada bundle tidak valid".to_string());
        }
        let pk_arr: [u8; MLKEM768_PK_LEN] = self
            .pq_pk
            .as_slice()
            .try_into()
            .map_err(|_| "Konversi ML-KEM-768 pubkey bundle gagal".to_string())?;
        let mlkem_pk = libcrux_ml_kem::mlkem768::MlKem768PublicKey::from(pk_arr);
        if !libcrux_ml_kem::mlkem768::validate_public_key(&mlkem_pk) {
            return Err("Public key ML-KEM-768 pada bundle tidak lolos validasi".to_string());
        }
        if self.signature.len() != 64 {
            return Err("Panjang tanda tangan bundle tidak valid".to_string());
        }
        let verifying_key = VerifyingKey::from_bytes(&self.identity.ed25519)
            .map_err(|e| format!("Kunci Ed25519 bundle tidak valid: {e}"))?;
        let sig_bytes: [u8; 64] = self
            .signature
            .as_slice()
            .try_into()
            .map_err(|_| "Konversi tanda tangan bundle gagal".to_string())?;
        let signature = Signature::from_bytes(&sig_bytes);
        let msg = SignedPrekeyBundle::canonical_sign_bytes(
            &self.user_id,
            &self.device_id,
            self.device_epoch,
            self.bundle_version,
            self.serial,
            &self.identity,
            &self.pq_pk,
        );
        verifying_key
            .verify_strict(&msg, &signature)
            .map_err(|_| "Tanda tangan cross-binding bundle tidak valid".to_string())
    }
}

#[derive(Clone, Debug)]
pub(crate) enum PeerVerificationBundle {
    Full(SignedPrekeyBundle),
    IdentityOnly(SignedIdentityBundle),
}

impl PeerVerificationBundle {
    pub fn verify_for_user(
        &self,
        expected_user_id: &str,
    ) -> Result<(&IdentityPubKeyPair, u64, u64), String> {
        self.verify_for_user_with_floor(expected_user_id, 1, 1)
    }

    pub fn verify_for_user_with_floor(
        &self,
        expected_user_id: &str,
        min_epoch: u64,
        min_serial: u64,
    ) -> Result<(&IdentityPubKeyPair, u64, u64), String> {
        let eff_epoch = min_epoch.max(1);
        let eff_serial = min_serial.max(1);
        match self {
            PeerVerificationBundle::Full(b) => {
                b.verify_bundle_for_user(Some(expected_user_id), eff_epoch, eff_serial)?;
                Ok((&b.identity, b.device_epoch, b.serial))
            }
            PeerVerificationBundle::IdentityOnly(b) => {
                b.verify_identity_for_user(Some(expected_user_id), eff_epoch, eff_serial)?;
                Ok((&b.identity, b.device_epoch, b.serial))
            }
        }
    }
}

impl SignedPrekeyBundle {
    pub fn to_identity_bundle(&self) -> SignedIdentityBundle {
        SignedIdentityBundle {
            user_id: self.user_id.clone(),
            device_id: self.device_id.clone(),
            device_epoch: self.device_epoch,
            bundle_version: self.bundle_version,
            serial: self.serial,
            identity: self.identity.clone(),
            pq_pk: self.pq_pk.clone(),
            signature: self.signature.clone(),
        }
    }

    /// Bytes kanonis tanda tangan identitas bundle jangka panjang (F-1).
    /// Sengaja TIDAK memasukkan `olm_otk` agar pool OTK sekali pakai dapat
    /// diklaim atomik tanpa mematahkan `bundle_signature`. Setiap OTK
    /// ditandatangani terpisah via [sign_olm_otk] / [verify_olm_otk].
    pub fn canonical_sign_bytes(
        user_id: &str,
        device_id: &str,
        device_epoch: u64,
        bundle_version: u32,
        serial: u64,
        identity: &IdentityPubKeyPair,
        pq_pk: &[u8],
    ) -> Vec<u8> {
        let mut buf = Vec::with_capacity(
            BUNDLE_DOMAIN.len()
                + 32
                + 32
                + user_id.len()
                + device_id.len()
                + 8
                + 4
                + 8
                + pq_pk.len()
                + 16,
        );
        buf.extend_from_slice(BUNDLE_DOMAIN);
        buf.extend_from_slice(&identity.x25519);
        buf.extend_from_slice(&identity.ed25519);
        push_len_prefixed(&mut buf, user_id.as_bytes());
        push_len_prefixed(&mut buf, device_id.as_bytes());
        buf.extend_from_slice(&device_epoch.to_be_bytes());
        buf.extend_from_slice(&bundle_version.to_be_bytes());
        buf.extend_from_slice(&serial.to_be_bytes());
        push_len_prefixed(&mut buf, pq_pk);
        buf
    }

    #[allow(clippy::too_many_arguments)]
    pub fn sign_bundle(
        user_id: String,
        device_id: String,
        device_epoch: u64,
        bundle_version: u32,
        serial: u64,
        x25519_pub: [u8; 32],
        ed_signing_key: &SigningKey,
        olm_otk_key_id: String,
        olm_otk: [u8; 32],
        pq_pk: Vec<u8>,
    ) -> Result<Self, String> {
        if pq_pk.len() != MLKEM768_PK_LEN {
            return Err(format!("Panjang ML-KEM-768 pubkey tidak valid: {}", pq_pk.len()));
        }
        let identity = IdentityPubKeyPair {
            x25519: x25519_pub,
            ed25519: ed_signing_key.verifying_key().to_bytes(),
        };
        let msg = Self::canonical_sign_bytes(
            &user_id,
            &device_id,
            device_epoch,
            bundle_version,
            serial,
            &identity,
            &pq_pk,
        );
        let sig = ed_signing_key.sign(&msg);
        let olm_otk_signature =
            sign_olm_otk(ed_signing_key, &user_id, &device_id, &olm_otk_key_id, &olm_otk);
        Ok(Self {
            user_id,
            device_id,
            device_epoch,
            bundle_version,
            serial,
            identity,
            olm_otk_key_id,
            olm_otk,
            olm_otk_signature,
            olm_otk_is_fallback: false,
            pq_pk,
            signature: sig.to_bytes().to_vec(),
        })
    }

    /// Memverifikasi *cross-binding* `IK_Ed25519` atas bundle jangka panjang,
    /// tanda tangan per-OTK (`olm_otk_signature`), validitas kunci ML-KEM-768,
    /// serta menolak *rollback* pasangan leksikografis `(device_epoch, serial)`.
    pub fn verify_bundle(
        &self,
        min_expected_epoch: u64,
        min_expected_serial: u64,
    ) -> Result<(), String> {
        self.verify_bundle_for_user(None, min_expected_epoch, min_expected_serial)
    }

    pub fn verify_bundle_for_user(
        &self,
        expected_user_id: Option<&str>,
        min_expected_epoch: u64,
        min_expected_serial: u64,
    ) -> Result<(), String> {
        self.to_identity_bundle().verify_identity_for_user(
            expected_user_id,
            min_expected_epoch,
            min_expected_serial,
        )?;
        if self.olm_otk_is_fallback {
            verify_olm_fallback_otk(
                &self.identity.ed25519,
                &self.user_id,
                &self.device_id,
                &self.olm_otk_key_id,
                &self.olm_otk,
                &self.olm_otk_signature,
            )
        } else {
            verify_olm_otk(
                &self.identity.ed25519,
                &self.user_id,
                &self.device_id,
                &self.olm_otk_key_id,
                &self.olm_otk,
                &self.olm_otk_signature,
            )
        }
    }
}

pub(crate) const INNER_HEADER_BINDING_MAGIC: &[u8; 5] = b"MKV2\x01";
pub(crate) const PQ_REKEY_SIG_DOMAIN_V2: &[u8] = b"mekaar-v2-pq-rekey-v2";

pub(crate) fn compute_transcript_hash(
    initiator: &IdentityPubKeyPair,
    responder: &IdentityPubKeyPair,
    pq_epoch: u64,
) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(TRANSCRIPT_DOMAIN);
    hasher.update(initiator.x25519);
    hasher.update(initiator.ed25519);
    hasher.update(responder.x25519);
    hasher.update(responder.ed25519);
    hasher.update(pq_epoch.to_be_bytes());
    let out = hasher.finalize();
    let mut hash = [0u8; 32];
    hash.copy_from_slice(&out);
    hash
}

/// R-C5: Mengikat `outer_key` pada rahasia ML-KEM-768, DH klasik `IK_X25519` kedua pihak,
/// serta `prev_outer_key` (nol pada epoch 1, kunci epoch sebelumnya pada epoch >= 2).
pub(crate) fn derive_pq_outer_key(
    ss_mlkem: &[u8; 32],
    olm_dh: &[u8; 32],
    prev_outer_key: &[u8; 32],
    transcript_hash: &[u8; 32],
) -> Zeroizing<[u8; 32]> {
    let mut ikm = Zeroizing::new([0u8; 96]);
    ikm[0..32].copy_from_slice(ss_mlkem);
    ikm[32..64].copy_from_slice(olm_dh);
    ikm[64..96].copy_from_slice(prev_outer_key);
    let hk = Hkdf::<Sha256>::new(Some(transcript_hash), ikm.as_ref());
    let mut okm = Zeroizing::new([0u8; 32]);
    hk.expand(PQ_OUTER_INFO, okm.as_mut())
        .expect("Panjang OKM 32-byte selalu valid untuk HKDF-SHA256");
    okm
}

pub(crate) fn compute_header_aad_digest(header: &V2EnvelopeHeader) -> [u8; 32] {
    let aad = header.canonical_aad();
    let digest = Sha256::digest(&aad);
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}

pub(crate) fn pack_inner_plaintext(header: &V2EnvelopeHeader, plaintext: &[u8]) -> Vec<u8> {
    let digest = compute_header_aad_digest(header);
    let mut out = Vec::with_capacity(INNER_HEADER_BINDING_MAGIC.len() + 32 + plaintext.len());
    out.extend_from_slice(INNER_HEADER_BINDING_MAGIC);
    out.extend_from_slice(&digest);
    out.extend_from_slice(plaintext);
    out
}

pub(crate) fn unpack_and_verify_inner_plaintext(
    header: &V2EnvelopeHeader,
    inner: &[u8],
) -> Result<Vec<u8>, String> {
    let prefix_len = INNER_HEADER_BINDING_MAGIC.len() + 32;
    if inner.len() < prefix_len || &inner[0..INNER_HEADER_BINDING_MAGIC.len()] != INNER_HEADER_BINDING_MAGIC {
        return Err("INNER_HEADER_BINDING_MISSING: Binding header-AAD di dalam Olm tidak valid".to_string());
    }
    let expected = compute_header_aad_digest(header);
    let actual = &inner[INNER_HEADER_BINDING_MAGIC.len()..prefix_len];
    let mut diff = 0u8;
    for i in 0..32 {
        diff |= expected[i] ^ actual[i];
    }
    if diff != 0 {
        return Err("INNER_HEADER_BINDING_MISMATCH: Header luar amplop tidak cocok dengan isi Olm".to_string());
    }
    Ok(inner[prefix_len..].to_vec())
}

fn canonical_pq_rekey_bytes(
    sender_id: &str,
    peer_user_id: &str,
    next_epoch: u64,
    ephemeral_pk: &[u8],
) -> Vec<u8> {
    let mut msg = Vec::with_capacity(
        PQ_REKEY_SIG_DOMAIN_V2.len() + sender_id.len() + peer_user_id.len() + 8 + ephemeral_pk.len() + 12,
    );
    msg.extend_from_slice(PQ_REKEY_SIG_DOMAIN_V2);
    push_len_prefixed(&mut msg, sender_id.as_bytes());
    push_len_prefixed(&mut msg, peer_user_id.as_bytes());
    msg.extend_from_slice(&next_epoch.to_be_bytes());
    push_len_prefixed(&mut msg, ephemeral_pk);
    msg
}

pub(crate) fn sign_pq_rekey(
    ed_signing_key: &SigningKey,
    sender_id: &str,
    peer_user_id: &str,
    next_epoch: u64,
    ephemeral_pk: &[u8],
) -> Vec<u8> {
    let msg = canonical_pq_rekey_bytes(sender_id, peer_user_id, next_epoch, ephemeral_pk);
    ed_signing_key.sign(&msg).to_bytes().to_vec()
}

pub(crate) fn verify_pq_rekey(
    peer_ed25519: &[u8; 32],
    sender_id: &str,
    receiver_id: &str,
    next_epoch: u64,
    ephemeral_pk: &[u8],
    signature_bytes: &[u8],
) -> Result<(), String> {
    if ephemeral_pk.len() != MLKEM768_PK_LEN {
        return Err("Panjang ephemeral ML-KEM-768 pubkey tidak valid".to_string());
    }
    let pk_arr: [u8; MLKEM768_PK_LEN] = ephemeral_pk
        .try_into()
        .map_err(|_| "Konversi ephemeral ML-KEM-768 pubkey gagal".to_string())?;
    let mlkem_pk = libcrux_ml_kem::mlkem768::MlKem768PublicKey::from(pk_arr);
    if !libcrux_ml_kem::mlkem768::validate_public_key(&mlkem_pk) {
        return Err("Ephemeral ML-KEM-768 pubkey PQ rekey tidak lolos validasi".to_string());
    }
    if signature_bytes.len() != 64 {
        return Err("Panjang tanda tangan PQ rekey tidak valid".to_string());
    }
    let vk = VerifyingKey::from_bytes(peer_ed25519)
        .map_err(|e| format!("Kunci Ed25519 lawan tidak valid: {e}"))?;
    let sig_arr: [u8; 64] = signature_bytes
        .try_into()
        .map_err(|_| "Konversi tanda tangan PQ rekey gagal".to_string())?;
    let sig = Signature::from_bytes(&sig_arr);
    let msg = canonical_pq_rekey_bytes(sender_id, receiver_id, next_epoch, ephemeral_pk);
    vk.verify_strict(&msg, &sig)
        .map_err(|_| "Tanda tangan PQ rekey tidak valid".to_string())
}

/// Payload kanonis SDP panggilan terotentikasi Protokol v2 (`mekaar-v2-call-sdp-v2`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct CallSdpV2Payload {
    pub sender_id: String,
    pub receiver_id: String,
    pub room_id: String,
    pub call_id: String,
    pub call_type: String,
    pub role: u8,
    pub sdp_seq: u64,
    pub bundle_epoch: u64,
    pub bundle_serial: u64,
    pub sdp_sha256: [u8; 32],
    pub fingerprints: Vec<[u8; 32]>,
    pub identity_ed25519: [u8; 32],
}

fn validate_call_sdp_id(field: &str, value: &str) -> Result<(), String> {
    if value.trim().is_empty() {
        return Err(format!("{field} wajib diisi"));
    }
    if value.chars().count() > CALL_SDP_MAX_ID_CHARS {
        return Err(format!("{field} melebihi batas {CALL_SDP_MAX_ID_CHARS} karakter"));
    }
    Ok(())
}

/// Serialisasi bytes kanonis persis sesuai spesifikasi Gelombang 4:
/// 1. domain ASCII `mekaar-v2-call-sdp-v2` tanpa length prefix
/// 2. `v` sebagai `u8` = 2
/// 3. `sender_id`, `receiver_id`, `room_id`, `call_id`, `call_type` (`u32` BE len + UTF-8)
/// 4. `role` sebagai `u8` (offer=1, answer=2)
/// 5. `sdp_seq`, `bundle_epoch`, `bundle_serial` sebagai `u64` BE
/// 6. `sdp_sha256` sebagai 32 byte mentah
/// 7. jumlah fingerprint sebagai `u16` BE, lalu tiap fingerprint 32 byte urut naik
/// 8. `identity_ed25519` sebagai 32 byte mentah
pub(crate) fn canonical_call_sdp_v2_bytes(payload: &CallSdpV2Payload) -> Result<Vec<u8>, String> {
    validate_call_sdp_id("sender_id", &payload.sender_id)?;
    validate_call_sdp_id("receiver_id", &payload.receiver_id)?;
    validate_call_sdp_id("room_id", &payload.room_id)?;
    validate_call_sdp_id("call_id", &payload.call_id)?;
    if payload.call_type != "voice" && payload.call_type != "video" {
        return Err("call_type wajib 'voice' atau 'video'".to_string());
    }
    if payload.role != 1 && payload.role != 2 {
        return Err("role wajib 1 (offer) atau 2 (answer)".to_string());
    }
    if payload.bundle_epoch < 1 || payload.bundle_serial < 1 {
        return Err("bundle_epoch dan bundle_serial wajib >= 1".to_string());
    }
    if payload.fingerprints.is_empty() || payload.fingerprints.len() > CALL_SDP_MAX_FINGERPRINTS {
        return Err(format!(
            "Jumlah fingerprint wajib 1..={CALL_SDP_MAX_FINGERPRINTS}"
        ));
    }
    for pair in payload.fingerprints.windows(2) {
        if pair[0] >= pair[1] {
            return Err("Himpunan fingerprint wajib unik dan terurut naik".to_string());
        }
    }

    let mut msg = Vec::with_capacity(256 + payload.fingerprints.len() * 32);
    msg.extend_from_slice(CALL_SDP_V2_DOMAIN);
    msg.push(CALL_SDP_V2_VERSION);
    push_len_prefixed(&mut msg, payload.sender_id.as_bytes());
    push_len_prefixed(&mut msg, payload.receiver_id.as_bytes());
    push_len_prefixed(&mut msg, payload.room_id.as_bytes());
    push_len_prefixed(&mut msg, payload.call_id.as_bytes());
    push_len_prefixed(&mut msg, payload.call_type.as_bytes());
    msg.push(payload.role);
    msg.extend_from_slice(&payload.sdp_seq.to_be_bytes());
    msg.extend_from_slice(&payload.bundle_epoch.to_be_bytes());
    msg.extend_from_slice(&payload.bundle_serial.to_be_bytes());
    msg.extend_from_slice(&payload.sdp_sha256);
    msg.extend_from_slice(&(payload.fingerprints.len() as u16).to_be_bytes());
    for fp in &payload.fingerprints {
        msg.extend_from_slice(fp);
    }
    msg.extend_from_slice(&payload.identity_ed25519);
    Ok(msg)
}

/// Menandatangani envelope SDP panggilan v2 dengan `IK_Ed25519` lokal.
pub(crate) fn sign_call_sdp_v2(
    ed_signing_key: &SigningKey,
    payload: &CallSdpV2Payload,
) -> Result<Vec<u8>, String> {
    if ed_signing_key.verifying_key().to_bytes() != payload.identity_ed25519 {
        return Err("identity_ed25519 tidak cocok dengan kunci lokal engine".to_string());
    }
    let msg = canonical_call_sdp_v2_bytes(payload)?;
    Ok(ed_signing_key.sign(&msg).to_bytes().to_vec())
}

/// Memverifikasi tanda tangan envelope SDP panggilan v2 secara *strict* (Ed25519).
pub(crate) fn verify_call_sdp_v2(
    payload: &CallSdpV2Payload,
    signature_bytes: &[u8],
) -> Result<(), String> {
    if signature_bytes.len() != 64 {
        return Err("Panjang tanda tangan SDP v2 tidak valid".to_string());
    }
    let msg = canonical_call_sdp_v2_bytes(payload)?;
    let vk = VerifyingKey::from_bytes(&payload.identity_ed25519)
        .map_err(|e| format!("Kunci Ed25519 peer SDP tidak valid: {e}"))?;
    let sig_arr: [u8; 64] = signature_bytes
        .try_into()
        .map_err(|_| "Konversi tanda tangan SDP gagal".to_string())?;
    let sig = Signature::from_bytes(&sig_arr);
    vk.verify_strict(&msg, &sig)
        .map_err(|_| "Tanda tangan SDP v2 tidak valid".to_string())
}

/// Menghitung *Safety Number* simetris 60 digit (12 grup x 5 digit) dari pasangan
/// identitas `(x25519, ed25519)` kedua pihak.
pub(crate) fn compute_safety_number(a: &IdentityPubKeyPair, b: &IdentityPubKeyPair) -> String {
    let (first, second) = if (a.x25519, a.ed25519) <= (b.x25519, b.ed25519) {
        (a, b)
    } else {
        (b, a)
    };
    let mut groups = Vec::with_capacity(12);
    for idx in 0u8..12u8 {
        let mut hasher = Sha256::new();
        hasher.update(SAFETY_NUMBER_DOMAIN);
        hasher.update([idx]);
        hasher.update(first.x25519);
        hasher.update(first.ed25519);
        hasher.update(second.x25519);
        hasher.update(second.ed25519);
        let digest = hasher.finalize();
        let val = u32::from_be_bytes([digest[0], digest[1], digest[2], digest[3]]) % 100_000;
        groups.push(format!("{val:05}"));
    }
    groups.join(" ")
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct V2EnvelopeHeader {
    pub v: u8,
    pub sender_id: String,
    pub room_id: String,
    pub pq_epoch: u64,
    pub pq_ct: Option<Vec<u8>>,
    pub pq_ephemeral_pk: Option<Vec<u8>>,
    pub pq_ephemeral_sig: Option<Vec<u8>>,
    pub pq_ack_epoch: Option<u64>,
    pub olm_is_prekey: bool,
}

impl V2EnvelopeHeader {
    /// AAD kanonis mengikat seluruh konteks amplop termasuk `room_id` (D-16 B)
    /// untuk mencegah *cross-room replay* antara room `normal` dan `guardian`.
    pub fn canonical_aad(&self) -> Vec<u8> {
        let mut buf = Vec::with_capacity(128 + self.sender_id.len() + self.room_id.len());
        buf.extend_from_slice(AAD_DOMAIN);
        buf.push(self.v);
        push_len_prefixed(&mut buf, self.sender_id.as_bytes());
        push_len_prefixed(&mut buf, self.room_id.as_bytes());
        buf.extend_from_slice(&self.pq_epoch.to_be_bytes());
        buf.push(u8::from(self.olm_is_prekey));
        match &self.pq_ack_epoch {
            Some(ep) => {
                buf.push(1);
                buf.extend_from_slice(&ep.to_be_bytes());
            }
            None => buf.push(0),
        }
        hash_optional_bytes(&mut buf, self.pq_ct.as_deref());
        hash_optional_bytes(&mut buf, self.pq_ephemeral_pk.as_deref());
        hash_optional_bytes(&mut buf, self.pq_ephemeral_sig.as_deref());
        buf
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct V2WireEnvelope {
    pub header: V2EnvelopeHeader,
    pub nonce: [u8; 24],
    pub ciphertext: Vec<u8>,
}

pub(crate) fn seal_outer(
    key: &[u8; 32],
    header: V2EnvelopeHeader,
    olm_bytes: &[u8],
) -> Result<V2WireEnvelope, String> {
    if header.v != 2 {
        return Err(format!("Versi amplop v2 tidak valid: {}", header.v));
    }
    let cipher = XChaCha20Poly1305::new(key.into());
    let mut nonce = [0u8; 24];
    rand::thread_rng().fill_bytes(&mut nonce);
    let aad = header.canonical_aad();
    let ciphertext = cipher
        .encrypt(
            XNonce::from_slice(&nonce),
            Payload {
                msg: olm_bytes,
                aad: &aad,
            },
        )
        .map_err(|_| "Enkripsi lapisan luar PQ gagal".to_string())?;
    Ok(V2WireEnvelope {
        header,
        nonce,
        ciphertext,
    })
}

pub(crate) fn open_outer(key: &[u8; 32], env: &V2WireEnvelope) -> Result<Vec<u8>, String> {
    if env.header.v != 2 {
        return Err(format!("Versi amplop tidak didukung: {}", env.header.v));
    }
    let cipher = XChaCha20Poly1305::new(key.into());
    let aad = env.header.canonical_aad();
    cipher
        .decrypt(
            XNonce::from_slice(&env.nonce),
            Payload {
                msg: &env.ciphertext,
                aad: &aad,
            },
        )
        .map_err(|_| "Verifikasi AEAD lapisan luar PQ gagal (MAC/AAD tidak cocok)".to_string())
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(crate) struct PendingPqRekey {
    pub next_epoch: u64,
    pub ephemeral_pk: Vec<u8>,
    pub ephemeral_sk: Vec<u8>,
    pub ephemeral_sig: Vec<u8>,
}

impl Drop for PendingPqRekey {
    fn drop(&mut self) {
        self.ephemeral_sk.zeroize();
    }
}

/// State *acknowledged PQ epoch* tanpa ratchet simetris kedua.
/// Menyimpan jendela terima terbatas `(current_epoch, previous_epoch)` agar
/// paket *in-flight* saat rotasi tetap terbaca hingga batas maksimum
/// `PQ_PREVIOUS_EPOCH_MAX_CURRENT_MESSAGES` (32 pesan epoch kini) atau
/// `PQ_PREVIOUS_EPOCH_TTL_MS` (7 hari), mana lebih dulu (F-6).
/// Ack lawan untuk epoch kini hanya menghentikan pengiriman ulang `outbound_pq_ct`
/// dan tidak lagi menghapus `previous_epoch` lebih awal (F-6/F-7).
#[derive(Clone, Debug, Serialize, Deserialize)]
pub(crate) struct PqEpochState {
    pub current_epoch: u64,
    pub current_key: [u8; 32],
    pub previous_epoch: Option<u64>,
    pub previous_key: Option<[u8; 32]>,
    pub outbound_pq_ct: Option<Vec<u8>>,
    pub pending_next_epoch: Option<PendingPqRekey>,
    pub last_acked_epoch: u64,
    #[serde(default)]
    pub ack_epoch_to_send: Option<u64>,
    #[serde(default)]
    pub previous_epoch_expires_at_ms: i64,
    #[serde(default)]
    pub previous_epoch_current_messages_remaining: u32,
}

impl Drop for PqEpochState {
    fn drop(&mut self) {
        self.current_key.zeroize();
        if let Some(prev) = &mut self.previous_key {
            prev.zeroize();
        }
    }
}

impl PqEpochState {
    pub fn new(epoch: u64, key: [u8; 32], outbound_pq_ct: Option<Vec<u8>>) -> Self {
        let last_acked_epoch = if outbound_pq_ct.is_some() {
            epoch.saturating_sub(1)
        } else {
            epoch
        };
        Self {
            current_epoch: epoch,
            current_key: key,
            previous_epoch: None,
            previous_key: None,
            outbound_pq_ct,
            pending_next_epoch: None,
            last_acked_epoch,
            ack_epoch_to_send: None,
            previous_epoch_expires_at_ms: 0,
            previous_epoch_current_messages_remaining: 0,
        }
    }

    /// Konstruktor eksplisit untuk sesi yang lahir dari dekripsi PreKey lawan
    /// (termasuk hasil konvergensi glare pihak yang kalah tie-breaker),
    /// menandai `ack_epoch_to_send = Some(epoch)` (F-7).
    pub fn new_inbound(epoch: u64, key: [u8; 32]) -> Self {
        let mut state = Self::new(epoch, key, None);
        state.ack_epoch_to_send = Some(epoch);
        state
    }

    pub fn key_for_epoch(&self, epoch: u64) -> Option<[u8; 32]> {
        if epoch == self.current_epoch {
            return Some(self.current_key);
        }
        if self.previous_epoch == Some(epoch) {
            return self.previous_key;
        }
        None
    }

    /// Mengosongkan `outbound_pq_ct` saja saat lawan mengakui epoch kini.
    /// Tidak menyentuh `previous_epoch` / `previous_key` (F-6/F-7).
    pub fn ack_outbound_ciphertext(&mut self, confirmed_epoch: u64) {
        if confirmed_epoch == self.current_epoch {
            self.outbound_pq_ct = None;
            self.last_acked_epoch = self.last_acked_epoch.max(self.current_epoch);
        }
    }

    /// Menjadwalkan pengiriman `pq_ack_epoch` untuk epoch kini pada pesan keluar berikutnya.
    pub fn arm_ack_for_epoch(&mut self, epoch: u64) {
        if epoch == self.current_epoch {
            self.ack_epoch_to_send = Some(epoch);
        }
    }

    /// Mengosongkan `ack_epoch_to_send` sesudah `seal_outer` sukses.
    pub fn clear_pending_ack(&mut self) {
        self.ack_epoch_to_send = None;
    }

    /// Menghapus dan men-zeroize `previous_epoch` beserta jendela waktunya.
    pub fn clear_previous_epoch(&mut self) {
        if let Some(prev) = &mut self.previous_key {
            prev.zeroize();
        }
        self.previous_epoch = None;
        self.previous_key = None;
        self.previous_epoch_expires_at_ms = 0;
        self.previous_epoch_current_messages_remaining = 0;
    }

    /// Memajukan epoch dan membuka jendela `previous_epoch` baru selama
    /// maks 32 pesan epoch kini atau 7 hari (mana lebih dulu).
    /// Sesuai Opsi 1A: pengirim `outbound_pq_ct` (`Some`) mengosongkan `ack_epoch_to_send`,
    /// sedangkan penerima `pq_ct` (`None`) menandai `ack_epoch_to_send = Some(new_epoch)`.
    pub fn advance_epoch(
        &mut self,
        new_epoch: u64,
        new_key: [u8; 32],
        outbound_pq_ct: Option<Vec<u8>>,
        now_ms: i64,
    ) {
        if new_epoch <= self.current_epoch {
            return;
        }
        if let Some(prev) = &mut self.previous_key {
            prev.zeroize();
        }
        self.previous_epoch = Some(self.current_epoch);
        self.previous_key = Some(self.current_key);
        self.previous_epoch_expires_at_ms = now_ms.saturating_add(PQ_PREVIOUS_EPOCH_TTL_MS);
        self.previous_epoch_current_messages_remaining = PQ_PREVIOUS_EPOCH_MAX_CURRENT_MESSAGES;
        self.current_epoch = new_epoch;
        self.current_key = new_key;
        self.outbound_pq_ct = outbound_pq_ct;
        self.pending_next_epoch = None;
        self.ack_epoch_to_send = if self.outbound_pq_ct.is_some() {
            None
        } else {
            Some(new_epoch)
        };
    }

    /// Menormalkan state JSON lama (memberi jendela penuh pada pengamatan pertama)
    /// dan mengedaluwarsakan `previous_epoch` bila melewati deadline atau sisa pesan habis.
    pub fn normalize_and_expire_previous(&mut self, now_ms: i64) {
        if self.previous_epoch.is_none() || self.previous_key.is_none() {
            self.clear_previous_epoch();
            return;
        }
        if self.previous_epoch_expires_at_ms == 0
            && self.previous_epoch_current_messages_remaining == 0
        {
            self.previous_epoch_expires_at_ms = now_ms.saturating_add(PQ_PREVIOUS_EPOCH_TTL_MS);
            self.previous_epoch_current_messages_remaining = PQ_PREVIOUS_EPOCH_MAX_CURRENT_MESSAGES;
            return;
        }
        if now_ms >= self.previous_epoch_expires_at_ms
            || self.previous_epoch_current_messages_remaining == 0
        {
            self.clear_previous_epoch();
        }
    }

    /// Mencatat satu dekripsi sukses pada `current_epoch` terhadap jendela 32 pesan.
    pub fn record_current_epoch_decrypt(&mut self, now_ms: i64) {
        self.normalize_and_expire_previous(now_ms);
        if self.previous_epoch.is_some() {
            self.previous_epoch_current_messages_remaining = self
                .previous_epoch_current_messages_remaining
                .saturating_sub(1);
            if self.previous_epoch_current_messages_remaining == 0 {
                self.clear_previous_epoch();
            }
        }
    }
}

fn push_len_prefixed(buf: &mut Vec<u8>, bytes: &[u8]) {
    let len = (bytes.len() as u32).to_be_bytes();
    buf.extend_from_slice(&len);
    buf.extend_from_slice(bytes);
}

fn hash_optional_bytes(buf: &mut Vec<u8>, opt: Option<&[u8]>) {
    match opt {
        Some(bytes) => {
            buf.push(1);
            let digest = Sha256::digest(bytes);
            buf.extend_from_slice(&digest);
        }
        None => buf.push(0),
    }
}
