//! Kontrak Fase 0C Gerbang 7:
//! - Jalur `v2-self` ("Pesan Tersimpan") berbasis AEAD simetris lokal.
//! - Event kontrol & konten terenkripsi *append-only* (`V2Payload`) untuk
//!   mencegah *in-place overwrite* yang memicu *skipped keys* yatim.
//! - Penegakan *single-active-device* berbasis `device_epoch` monotonik.

use std::collections::HashMap;

use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    XChaCha20Poly1305, XNonce,
};
use rand::RngCore;
use serde::{Deserialize, Serialize};

use crate::protocol_v2::media_v2::MediaAttachmentV2;
use crate::protocol_v2::store::CryptoStore;

const SELF_MAGIC: &[u8; 4] = b"MKSF";
const SELF_VERSION: u8 = 2;
const SELF_HEADER_LEN: usize = 4 + 1 + 24;

fn self_aad(user_id: &str, room_id: &str) -> Vec<u8> {
    format!("mekaar-v2-self|{user_id}|{room_id}").into_bytes()
}

/// Mengenkripsi pesan lokal `v2-self` ("Pesan Tersimpan") tanpa melalui ratchet Olm 2 pihak.
pub(crate) fn seal_self_message(
    store: &CryptoStore,
    user_id: &str,
    room_id: &str,
    plaintext: &[u8],
) -> Result<Vec<u8>, String> {
    let key = store.get_or_create_self_key(user_id)?;
    let cipher = XChaCha20Poly1305::new(key.as_ref().into());
    let mut nonce = [0u8; 24];
    rand::thread_rng().fill_bytes(&mut nonce);

    let aad = self_aad(user_id, room_id);
    let ct = cipher
        .encrypt(
            XNonce::from_slice(&nonce),
            Payload {
                msg: plaintext,
                aad: &aad,
            },
        )
        .map_err(|_| "Gagal mengenkripsi pesan v2-self".to_string())?;

    let mut out = Vec::with_capacity(SELF_HEADER_LEN + ct.len());
    out.extend_from_slice(SELF_MAGIC);
    out.push(SELF_VERSION);
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&ct);
    Ok(out)
}

/// Mendekripsi pesan lokal `v2-self` dan memastikan AAD `user_id` + `room_id` cocok.
pub(crate) fn open_self_message(
    store: &CryptoStore,
    user_id: &str,
    room_id: &str,
    blob: &[u8],
) -> Result<Vec<u8>, String> {
    if blob.len() < SELF_HEADER_LEN + 16 {
        return Err("Blob pesan v2-self terlalu pendek".to_string());
    }
    if &blob[0..4] != SELF_MAGIC {
        return Err("Magic header v2-self tidak valid".to_string());
    }
    if blob[4] != SELF_VERSION {
        return Err(format!("Versi v2-self tidak didukung: {}", blob[4]));
    }

    let key = store.get_or_create_self_key(user_id)?;
    let cipher = XChaCha20Poly1305::new(key.as_ref().into());
    let nonce = &blob[5..29];
    let ct = &blob[29..];
    let aad = self_aad(user_id, room_id);

    cipher
        .decrypt(
            XNonce::from_slice(nonce),
            Payload {
                msg: ct,
                aad: &aad,
            },
        )
        .map_err(|_| "Autentikasi pesan v2-self gagal".to_string())
}

/// Amplop payload terenkripsi ber-versi yang selalu bersifat *append-only*.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub(crate) struct V2PayloadEnvelope {
    pub v: u8,
    pub payload: V2Payload,
}

impl V2PayloadEnvelope {
    pub fn new(payload: V2Payload) -> Self {
        Self { v: 2, payload }
    }

    pub fn encode_json(&self) -> Result<Vec<u8>, String> {
        serde_json::to_vec(self).map_err(|e| format!("Gagal encode V2PayloadEnvelope: {e}"))
    }

    pub fn decode_json(bytes: &[u8]) -> Result<Self, String> {
        let env: Self = serde_json::from_slice(bytes)
            .map_err(|e| format!("Gagal decode V2PayloadEnvelope: {e}"))?;
        if env.v != 2 {
            return Err(format!("Versi V2PayloadEnvelope tidak didukung: {}", env.v));
        }
        Ok(env)
    }
}

/// Semua mutasi pesan (reaksi, edit, live-location) dikirim sebagai event baru *append-only*,
/// bukan menimpa `messages.content` secara *in-place*.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub(crate) enum V2Payload {
    Text {
        body: String,
        reply_to_id: Option<String>,
    },
    Media {
        attachment: MediaAttachmentV2,
        caption: Option<String>,
        reply_to_id: Option<String>,
    },
    Reaction {
        target_message_id: String,
        emoji: String,
        remove: bool,
    },
    Edit {
        target_message_id: String,
        new_body: String,
        edited_at_ms: i64,
    },
    LiveLocationUpdate {
        session_id: String,
        lat: f64,
        lng: f64,
        accuracy_m: f32,
        expires_at_ms: i64,
        #[serde(default)]
        updated_at_ms: i64,
        #[serde(default = "default_true")]
        is_active: bool,
    },
}

fn default_true() -> bool {
    true
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct DeviceEpochState {
    current_epoch: u64,
    active_device_id: Option<String>,
    revoked_devices: Vec<(String, u64)>,
}

/// Kontrak *single-active-device* untuk `user_devices` (D-9 A):
/// registrasi `device_id` baru menaikkan `device_epoch` secara monotonik,
/// otomatis mencabut perangkat lama, dan menolak operasi dari perangkat/epoch basi.
#[derive(Clone, Debug, Default)]
pub(crate) struct DeviceEpochRegistry {
    users: HashMap<String, DeviceEpochState>,
}

impl DeviceEpochRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn register_device(&mut self, user_id: &str, device_id: &str) -> u64 {
        let state = self.users.entry(user_id.to_string()).or_default();
        if state.active_device_id.as_deref() == Some(device_id) {
            return state.current_epoch;
        }
        if let Some(old_device_id) = state.active_device_id.take() {
            state
                .revoked_devices
                .push((old_device_id, state.current_epoch));
        }
        state.current_epoch = state
            .current_epoch
            .checked_add(1)
            .expect("Overflow device_epoch");
        state.active_device_id = Some(device_id.to_string());
        state.current_epoch
    }

    pub fn verify_active_device(
        &self,
        user_id: &str,
        device_id: &str,
        device_epoch: u64,
    ) -> Result<(), String> {
        let state = self
            .users
            .get(user_id)
            .ok_or_else(|| format!("Pengguna {user_id} belum memiliki perangkat aktif"))?;
        if state.active_device_id.as_deref() != Some(device_id) {
            return Err(format!(
                "Perangkat {device_id} tidak aktif atau sudah dicabut untuk {user_id}"
            ));
        }
        if device_epoch != state.current_epoch {
            return Err(format!(
                "device_epoch basi untuk {user_id}: diterima {device_epoch}, aktif {}",
                state.current_epoch
            ));
        }
        Ok(())
    }

    pub fn is_revoked(&self, user_id: &str, device_id: &str) -> bool {
        self.users
            .get(user_id)
            .map(|state| {
                state
                    .revoked_devices
                    .iter()
                    .any(|(revoked_id, _)| revoked_id == device_id)
            })
            .unwrap_or(false)
    }
}
