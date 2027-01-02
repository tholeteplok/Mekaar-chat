//! Permukaan FFI tipis Protokol v2 untuk `flutter_rust_bridge` (Fase 1C).
//!
//! Seluruh kunci rahasia & state kripto tetap berada di dalam registry Rust
//! (`V2EngineHandle` terisolasi per `handle_id` di belakang `Mutex`), sehingga
//! tidak ada raw secret yang menyeberang ke heap Dart GC.

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use lazy_static::lazy_static;

use crate::api::memory_guard;
use crate::protocol_v2::contracts::{open_self_message, seal_self_message};
use crate::protocol_v2::engine::{ProtocolEngine, VodozemacPqEngine};
use crate::protocol_v2::group_sender_keys::{
    GroupMessageEnvelope, GroupSenderKeyEngine, SkdmPayload,
};
use crate::protocol_v2::media_v2::{decrypt_file_mkst_v2, encrypt_file_mkst_v2};
use crate::protocol_v2::pq_layer::{
    IdentityPubKeyPair, PeerVerificationBundle, SignedIdentityBundle, SignedPrekeyBundle,
    V2WireEnvelope,
};
use crate::protocol_v2::store::CryptoStore;

struct V2EngineHandle {
    user_id: String,
    db_path: String,
    store: Arc<CryptoStore>,
    engine: VodozemacPqEngine,
    group: GroupSenderKeyEngine,
}

static NEXT_HANDLE_ID: AtomicU64 = AtomicU64::new(1);

lazy_static! {
    static ref ENGINE_REGISTRY: Mutex<HashMap<u64, Arc<Mutex<V2EngineHandle>>>> =
        Mutex::new(HashMap::new());
    static ref ENGINE_LIFECYCLE_LOCK: Mutex<()> = Mutex::new(());
    /// Handle yang sedang di-evict/ditutup: clone baru ditolak selama
    /// menunggu clone in-flight lepas, sebelum registry dikeluarkan.
    static ref EVICTING_HANDLES: Mutex<HashSet<u64>> = Mutex::new(HashSet::new());
}

use zeroize::Zeroizing;

fn lock_engine_lifecycle() -> std::sync::MutexGuard<'static, ()> {
    ENGINE_LIFECYCLE_LOCK.lock().unwrap_or_else(|e| {
        ENGINE_LIFECYCLE_LOCK.clear_poison();
        e.into_inner()
    })
}

fn normalize_db_path(raw: &str) -> String {
    let trimmed = raw.trim();
    let path = Path::new(trimmed);
    if let Ok(canon) = std::fs::canonicalize(path) {
        return canon.to_string_lossy().into_owned();
    }
    if let (Some(parent), Some(name)) = (path.parent(), path.file_name()) {
        if let Ok(canon_parent) = std::fs::canonicalize(parent) {
            return canon_parent.join(name).to_string_lossy().into_owned();
        }
    }
    path.to_string_lossy().into_owned()
}

fn is_redb_lock_error(err: &str) -> bool {
    let lower = err.to_lowercase();
    lower.contains("already open") || lower.contains("cannot acquire lock")
}

fn lock_engine_registry(
) -> std::sync::MutexGuard<'static, HashMap<u64, Arc<Mutex<V2EngineHandle>>>> {
    ENGINE_REGISTRY.lock().unwrap_or_else(|e| {
        ENGINE_REGISTRY.clear_poison();
        e.into_inner()
    })
}

/// Batas tunggu `lock_handle` (C5): operasi FFI yang memegang mutex
/// handle lebih lama dari ini tidak menyandera penutupan/operasi
/// berikutnya selamanya; pemanggil menerima error bertipe dan
/// handle tetap terdaftar untuk dicoba lagi.
const LOCK_HANDLE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

fn lock_mutex_bounded<'a, T>(
    mutex: &'a Mutex<T>,
    timeout: std::time::Duration,
) -> Result<std::sync::MutexGuard<'a, T>, String> {
    let deadline = std::time::Instant::now() + timeout;
    loop {
        match mutex.try_lock() {
            Ok(guard) => return Ok(guard),
            Err(std::sync::TryLockError::Poisoned(e)) => {
                mutex.clear_poison();
                return Ok(e.into_inner());
            }
            Err(std::sync::TryLockError::WouldBlock) => {
                if std::time::Instant::now() >= deadline {
                    return Err(
                        "LOCK_HANDLE_TIMEOUT: mutex handle engine v2 masih dipegang operasi lain"
                            .to_string(),
                    );
                }
                std::thread::sleep(std::time::Duration::from_millis(2));
            }
        }
    }
}

fn lock_handle<'a>(
    handle: &'a Arc<Mutex<V2EngineHandle>>,
) -> Result<std::sync::MutexGuard<'a, V2EngineHandle>, String> {
    lock_mutex_bounded(handle, LOCK_HANDLE_TIMEOUT)
}

fn get_handle(handle_id: u64) -> Result<Arc<Mutex<V2EngineHandle>>, String> {
    {
        let evicting = EVICTING_HANDLES.lock().unwrap_or_else(|e| {
            EVICTING_HANDLES.clear_poison();
            e.into_inner()
        });
        if evicting.contains(&handle_id) {
            return Err(format!(
                "Handle engine v2 {handle_id} tidak ditemukan"
            ));
        }
    }
    let registry = lock_engine_registry();
    registry
        .get(&handle_id)
        .cloned()
        .ok_or_else(|| format!("Handle engine v2 {handle_id} tidak ditemukan"))
}

fn mark_evicting(ids: &[u64]) {
    let mut evicting = EVICTING_HANDLES.lock().unwrap_or_else(|e| {
        EVICTING_HANDLES.clear_poison();
        e.into_inner()
    });
    for id in ids {
        evicting.insert(*id);
    }
}

fn unmark_evicting(ids: &[u64]) {
    let mut evicting = EVICTING_HANDLES.lock().unwrap_or_else(|e| {
        EVICTING_HANDLES.clear_poison();
        e.into_inner()
    });
    for id in ids {
        evicting.remove(id);
    }
}

/// Tunggu clone in-flight lepas SELAGI handle masih di registry.
/// `expected` = registry (1) + clone lokal pemanggil (1). Clone baru
/// sudah ditolak lewat penanda evicting, jadi hitungan hanya turun.
/// Timeout mengembalikan false dan pemanggil membatalkan evict tanpa
/// mengeluarkan handle sehat dari registry.
fn wait_for_handle_clones(handle: &Arc<Mutex<V2EngineHandle>>) -> bool {
    {
        // Mutex masih dipegang melewati batas: evict dibatalkan,
        // handle sehat tetap terdaftar (close belum terkonfirmasi).
        if lock_handle(handle).is_err() {
            return false;
        }
    }
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while Arc::strong_count(handle) > 2 {
        if std::time::Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    true
}

fn wait_and_drop_handle(handle: Arc<Mutex<V2EngineHandle>>) {
    // Tunggu operasi FFI yang sedang memegang mutex selesai terlebih
    // dulu, berbatas waktu: timeout tidak menggantung penutupan;
    // Arc terakhir yang lepas tetap men-drop redb.
    {
        drop(lock_handle(&handle));
    }
    // Tunggu kloning Arc in-flight lain lepas agar redb::Database
    // benar-benar di-drop sebelum CryptoStore::open berikutnya berjalan.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while Arc::strong_count(&handle) > 1 && std::time::Instant::now() < deadline {
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    drop(handle);
}

pub(crate) fn close_all_engines() -> usize {
    let _lifecycle = lock_engine_lifecycle();
    let snapshot: Vec<(u64, Arc<Mutex<V2EngineHandle>>)> = {
        let registry = lock_engine_registry();
        registry.iter().map(|(id, h)| (*id, h.clone())).collect()
    };
    let ids: Vec<u64> = snapshot.iter().map(|(id, _)| *id).collect();
    mark_evicting(&ids);
    // Tunggu clone lepas sebelum mengeluarkan dari registry; yang
    // timeout tetap terdaftar (sehat) dan penandanya dicabut.
    let mut ready_ids = Vec::new();
    for (id, handle) in &snapshot {
        if wait_for_handle_clones(handle) {
            ready_ids.push(*id);
        }
    }
    drop(snapshot);
    let drained: Vec<Arc<Mutex<V2EngineHandle>>> = {
        let mut registry = lock_engine_registry();
        ready_ids
            .iter()
            .filter_map(|id| registry.remove(id))
            .collect()
    };
    unmark_evicting(&ids);
    let count = drained.len();
    for handle in drained {
        wait_and_drop_handle(handle);
    }
    count
}

fn bytes_to_32(bytes: &[u8], label: &str) -> Result<[u8; 32], String> {
    bytes
        .try_into()
        .map_err(|_| format!("Panjang {label} harus 32 byte, diterima {} byte", bytes.len()))
}

#[derive(serde::Deserialize)]
struct V2InitOutboundContextRequest {
    expected_peer_user_id: String,
    #[serde(default)]
    allow_session_overwrite: bool,
    #[serde(default)]
    min_bundle_epoch: Option<u64>,
    #[serde(default)]
    min_bundle_serial: Option<u64>,
    bundle: SignedPrekeyBundle,
}

#[derive(serde::Deserialize)]
struct V2ResetPeerSessionRequest {
    peer_user_id: String,
    #[serde(default)]
    preserve_if_identity: Option<IdentityPubKeyPair>,
    #[serde(default)]
    min_bundle_epoch: Option<u64>,
    #[serde(default)]
    min_bundle_serial: Option<u64>,
}

#[derive(serde::Deserialize)]
struct V2DecryptContextRequest {
    expected_room_id: String,
    expected_sender_id: String,
    #[serde(default)]
    peer_bundle_json: Option<String>,
    #[serde(default)]
    min_bundle_epoch: Option<u64>,
    #[serde(default)]
    min_bundle_serial: Option<u64>,
    envelope: V2WireEnvelope,
}

#[derive(serde::Deserialize)]
struct V2GroupDecryptContextRequest {
    expected_group_id: String,
    expected_sender_id: String,
    envelope: GroupMessageEnvelope,
}

#[derive(serde::Deserialize)]
#[serde(tag = "namespace", rename_all = "lowercase")]
enum V2AckStagingRequest {
    Dm {
        peer_user_id: String,
        room_id: String,
        message_id: String,
    },
    Group {
        group_id: String,
        sender_id: String,
        message_id: String,
    },
}

pub struct V2IdentityDto {
    pub x25519: Vec<u8>,
    pub ed25519: Vec<u8>,
}

pub struct V2MkstEncryptDto {
    pub ciphertext_hash: Vec<u8>,
    pub orig_size: u64,
    pub padded_plaintext_size: u64,
    pub wire_size: u64,
    pub chunk_count: u64,
}

pub struct V2GroupSyncDto {
    pub rotated: bool,
    pub new_skdm_json: Option<String>,
    pub removed_members: Vec<String>,
    pub added_members: Vec<String>,
}

// ── Lifecycle ──────────────────────────────────────────────────────────────

pub fn v2_init_engine(
    user_id: String,
    db_path: String,
    master_key_slot_id: u64,
) -> Result<u64, String> {
    if user_id.trim().is_empty() {
        return Err("user_id tidak boleh kosong".to_string());
    }
    let master_key = Zeroizing::new(memory_guard::with_key(master_key_slot_id, |k| Ok(*k))?);
    let _lifecycle = lock_engine_lifecycle();
    let normalized_path = normalize_db_path(&db_path);

    // Snapshot daftar handle di bawah registry lock lalu SEGERA lepas registry lock
    // agar tidak menahan seluruh engine lain saat mengunci tiap handle.
    let snapshot: Vec<(u64, Arc<Mutex<V2EngineHandle>>)> = {
        let registry = lock_engine_registry();
        registry.iter().map(|(id, h)| (*id, h.clone())).collect()
    };
    let mut matched: Vec<(u64, Arc<Mutex<V2EngineHandle>>)> = Vec::new();
    for (id, handle) in snapshot {
        let guard = lock_handle(&handle)?;
        if guard.db_path == normalized_path {
            if guard.user_id != user_id || !guard.store.matches_master_key(&master_key) {
                return Err(
                    "REDB_HANDLE_AUTH_MISMATCH: kredensial tidak cocok dengan handle aktif; evict dibatalkan."
                        .to_string(),
                );
            }
            drop(guard);
            matched.push((id, handle));
        }
    }
    if !matched.is_empty() {
        let matched_ids: Vec<u64> = matched.iter().map(|(id, _)| *id).collect();
        mark_evicting(&matched_ids);
        // Tunggu clone in-flight lepas SEBELUM mengeluarkan handle dari
        // registry. Clone yang lebih lama dari batas tidak lagi membuat
        // init gagal sambil menghilangkan handle sehat: evict dibatalkan,
        // penanda dicabut, handle tetap terdaftar dan dapat dipakai.
        let mut all_released = true;
        for (_, handle) in &matched {
            if !wait_for_handle_clones(handle) {
                all_released = false;
                break;
            }
        }
        if !all_released {
            unmark_evicting(&matched_ids);
            return Err(
                "REDB_LOCKED: handle aktif masih dipakai operasi lain; evict dibatalkan."
                    .to_string(),
            );
        }
        drop(matched);
        let evicted: Vec<Arc<Mutex<V2EngineHandle>>> = {
            let mut registry = lock_engine_registry();
            matched_ids
                .iter()
                .filter_map(|id| registry.remove(id))
                .collect()
        };
        unmark_evicting(&matched_ids);
        for handle in evicted {
            wait_and_drop_handle(handle);
        }
    }

    let mut attempt = 0u32;
    let store = loop {
        attempt += 1;
        match CryptoStore::open(Path::new(&db_path), *master_key) {
            Ok(s) => break Arc::new(s),
            Err(err) if attempt < 10 && is_redb_lock_error(&err) => {
                std::thread::sleep(std::time::Duration::from_millis(25));
            }
            Err(err) => return Err(err),
        }
    };
    let engine = VodozemacPqEngine::open_or_create(user_id.clone(), store.clone())?;
    let group = GroupSenderKeyEngine::new(user_id.clone(), store.clone());

    let handle_id = NEXT_HANDLE_ID.fetch_add(1, Ordering::SeqCst);
    let mut registry = lock_engine_registry();
    registry.insert(
        handle_id,
        Arc::new(Mutex::new(V2EngineHandle {
            user_id,
            db_path: normalized_path,
            store,
            engine,
            group,
        })),
    );
    Ok(handle_id)
}

/// Menutup satu handle. `true` = handle sudah tidak terdaftar
/// (baru saja dikeluarkan di sini, sudah ditutup sebelumnya, atau
/// dikeluarkan `close_all_engines`/evict init) sehingga Dart boleh
/// menganggap penutupan terkonfirmasi dan berhenti retry.
/// `false` HANYA bila handle masih terdaftar sesudah batas tunggu
/// clone in-flight: evict dibatalkan, handle sehat tetap hidup,
/// dan Dart wajib mengarantina + mencoba lagi (C5). Mencampur
/// kedua arti itu membuat handle yang sudah tertutup dikarantina
/// dan di-retry selamanya.
pub fn v2_close_engine(handle_id: u64) -> bool {
    let _lifecycle = lock_engine_lifecycle();
    let existing = {
        let registry = lock_engine_registry();
        registry.get(&handle_id).cloned()
    };
    let Some(handle) = existing else {
        // Sudah tidak terdaftar = sudah tertutup.
        return true;
    };
    mark_evicting(&[handle_id]);
    if !wait_for_handle_clones(&handle) {
        unmark_evicting(&[handle_id]);
        return false;
    }
    drop(handle);
    let removed = {
        let mut registry = lock_engine_registry();
        registry.remove(&handle_id)
    };
    unmark_evicting(&[handle_id]);
    if let Some(handle) = removed {
        wait_and_drop_handle(handle);
    }
    // Handle tidak lagi di registry pada kedua cabang ini.
    true
}

pub fn v2_local_identity(handle_id: u64) -> Result<V2IdentityDto, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    let id = guard.engine.local_identity()?;
    Ok(V2IdentityDto {
        x25519: id.x25519.to_vec(),
        ed25519: id.ed25519.to_vec(),
    })
}

pub fn v2_export_signed_bundle_json(
    handle_id: u64,
    device_id: String,
    device_epoch: u64,
) -> Result<String, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    let bundle = guard.engine.export_signed_bundle(&device_id, device_epoch)?;
    serde_json::to_string(&bundle).map_err(|e| format!("Serialisasi bundle v2 gagal: {e}"))
}

pub fn v2_refill_prekeys_json(
    handle_id: u64,
    device_id: String,
    target_count: u32,
) -> Result<String, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    let batch = guard
        .engine
        .refill_prekeys(&device_id, target_count as usize)?;
    serde_json::to_string(&batch).map_err(|e| format!("Serialisasi batch prekey v2 gagal: {e}"))
}

pub fn v2_mark_prekeys_published(handle_id: u64) -> Result<(), String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    guard.engine.mark_prekeys_published()
}

pub fn v2_needs_fallback_rotation(handle_id: u64) -> Result<bool, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    guard.engine.needs_fallback_rotation()
}

pub fn v2_rotate_fallback_key_json(handle_id: u64, device_id: String) -> Result<String, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    let fb = guard.engine.rotate_fallback_key(&device_id)?;
    serde_json::to_string(&fb).map_err(|e| format!("Serialisasi fallback key v2 gagal: {e}"))
}

pub fn v2_reset_peer_session(handle_id: u64, peer_user_id: String) -> Result<bool, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    if peer_user_id.trim_start().starts_with('{') {
        let req: V2ResetPeerSessionRequest = serde_json::from_str(&peer_user_id)
            .map_err(|e| format!("Deserialisasi V2ResetPeerSessionRequest gagal: {e}"))?;
        if req.peer_user_id.trim().is_empty() {
            return Err("CONTEXT_REQUIRED: peer_user_id reset tidak boleh kosong".to_string());
        }
        if let (Some(ep), Some(ser)) = (req.min_bundle_epoch, req.min_bundle_serial) {
            guard
                .engine
                .record_peer_bundle_floor(&req.peer_user_id, ep, ser)?;
        }
        guard
            .engine
            .reset_peer_session_unless_identity(&req.peer_user_id, req.preserve_if_identity.as_ref())
    } else {
        guard
            .engine
            .reset_peer_session_unless_identity(&peer_user_id, None)
    }
}

pub fn v2_compute_safety_number(
    handle_id: u64,
    peer_x25519: Vec<u8>,
    peer_ed25519: Vec<u8>,
) -> Result<String, String> {
    let peer_identity = IdentityPubKeyPair {
        x25519: bytes_to_32(&peer_x25519, "peer_x25519")?,
        ed25519: bytes_to_32(&peer_ed25519, "peer_ed25519")?,
    };
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    guard.engine.compute_safety_number_with(&peer_identity)
}

// ── 1:1 Olm + PQ ───────────────────────────────────────────────────────────

/// Menginisialisasi sesi outbound dari wrapper JSON `V2InitOutboundContextRequest`
/// (wajib membawa `expected_peer_user_id`; JSON `SignedPrekeyBundle` mentah ditolak).
/// Memisahkan izin `allow_identity_change` dari `allow_session_overwrite` tanpa
/// mengubah tanda tangan FFI.
pub fn v2_init_outbound_session(
    handle_id: u64,
    peer_bundle_json: String,
    allow_identity_change: bool,
) -> Result<bool, String> {
    let req: V2InitOutboundContextRequest = serde_json::from_str(&peer_bundle_json).map_err(|e| {
        format!(
            "CONTEXT_REQUIRED: v2_init_outbound_session wajib wrapper V2InitOutboundContextRequest ({e})"
        )
    })?;
    if req.expected_peer_user_id.trim().is_empty() {
        return Err("CONTEXT_REQUIRED: expected_peer_user_id tidak boleh kosong".to_string());
    }
    let external_min_floor = match (req.min_bundle_epoch, req.min_bundle_serial) {
        (Some(ep), Some(ser)) if ep >= 1 && ser >= 1 => Some((ep, ser)),
        _ => None,
    };
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    guard.engine.init_outbound_session_for_peer_with_floor(
        &req.bundle,
        Some(req.expected_peer_user_id.as_str()),
        allow_identity_change,
        req.allow_session_overwrite,
        external_min_floor,
    )
}

pub fn v2_encrypt_message_json(
    handle_id: u64,
    peer_user_id: String,
    room_id: String,
    plaintext: Vec<u8>,
) -> Result<String, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    let env = guard
        .engine
        .encrypt_message(&peer_user_id, &room_id, &plaintext)?;
    serde_json::to_string(&env).map_err(|e| format!("Serialisasi amplop v2 gagal: {e}"))
}

/// Mendekripsi amplop 1:1 wajib dari wrapper `V2DecryptContextRequest`
/// (mengikat `expected_room_id`, `expected_sender_id`, dan `peer_bundle_json`
/// pada kontak pertama; JSON `V2WireEnvelope` mentah ditolak tanpa mengubah FFI).
pub fn v2_decrypt_envelope_json(
    handle_id: u64,
    message_id: String,
    peer_user_id: String,
    peer_x25519: Vec<u8>,
    peer_ed25519: Vec<u8>,
    envelope_json: String,
) -> Result<Vec<u8>, String> {
    let peer_identity = IdentityPubKeyPair {
        x25519: bytes_to_32(&peer_x25519, "peer_x25519")?,
        ed25519: bytes_to_32(&peer_ed25519, "peer_ed25519")?,
    };
    let req: V2DecryptContextRequest = serde_json::from_str(&envelope_json).map_err(|e| {
        format!(
            "CONTEXT_REQUIRED: v2_decrypt_envelope_json wajib wrapper V2DecryptContextRequest ({e})"
        )
    })?;
    if req.expected_room_id.trim().is_empty() || req.expected_sender_id.trim().is_empty() {
        return Err(
            "CONTEXT_REQUIRED: expected_room_id dan expected_sender_id tidak boleh kosong"
                .to_string(),
        );
    }
    if req.expected_sender_id != peer_user_id {
        return Err(format!(
            "SENDER_ID_MISMATCH: expected_sender_id ({}) != peer_user_id ({peer_user_id})",
            req.expected_sender_id
        ));
    }
    let peer_bundle = match req.peer_bundle_json.as_deref() {
        Some(raw) if !raw.trim().is_empty() => {
            if let Ok(full) = serde_json::from_str::<SignedPrekeyBundle>(raw) {
                Some(PeerVerificationBundle::Full(full))
            } else {
                let identity_only: SignedIdentityBundle = serde_json::from_str(raw)
                    .map_err(|e| format!("Deserialisasi peer_bundle_json gagal: {e}"))?;
                Some(PeerVerificationBundle::IdentityOnly(identity_only))
            }
        }
        _ => None,
    };
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    if let (Some(ep), Some(ser)) = (req.min_bundle_epoch, req.min_bundle_serial) {
        guard
            .engine
            .record_peer_bundle_floor(&peer_user_id, ep, ser)?;
    }
    guard.engine.decrypt_envelope_with_strict_context(
        &message_id,
        &peer_user_id,
        &peer_identity,
        &req.expected_room_id,
        peer_bundle.as_ref(),
        &req.envelope,
    )
}

pub fn v2_ack_message_persisted(handle_id: u64, message_id: String) -> Result<bool, String> {
    let req: V2AckStagingRequest = serde_json::from_str(&message_id).map_err(|e| {
        format!(
            "ACK_NAMESPACE_REQUIRED: v2_ack_message_persisted wajib payload JSON V2AckStagingRequest ({e})"
        )
    })?;
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    match req {
        V2AckStagingRequest::Dm {
            peer_user_id,
            room_id,
            message_id,
        } => {
            if peer_user_id.trim().is_empty()
                || room_id.trim().is_empty()
                || message_id.trim().is_empty()
            {
                return Err(
                    "ACK_NAMESPACE_REQUIRED: peer_user_id, room_id, dan message_id DM tidak boleh kosong"
                        .to_string(),
                );
            }
            guard
                .engine
                .ack_message_persisted(&peer_user_id, &room_id, &message_id)
        }
        V2AckStagingRequest::Group {
            group_id,
            sender_id,
            message_id,
        } => {
            if group_id.trim().is_empty()
                || sender_id.trim().is_empty()
                || message_id.trim().is_empty()
            {
                return Err(
                    "ACK_NAMESPACE_REQUIRED: group_id, sender_id, dan message_id grup tidak boleh kosong"
                        .to_string(),
                );
            }
            guard
                .group
                .ack_message_persisted(&group_id, &sender_id, &message_id)
        }
    }
}

pub fn v2_list_pending_staged(handle_id: u64) -> Result<Vec<String>, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    guard.engine.list_pending_staged_messages()
}

pub fn v2_initiate_pq_rekey(handle_id: u64, peer_user_id: String) -> Result<(), String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    guard.engine.initiate_pq_rekey(&peer_user_id)
}

// ── v2-self ────────────────────────────────────────────────────────────────

pub fn v2_seal_self_message(
    handle_id: u64,
    room_id: String,
    plaintext: Vec<u8>,
) -> Result<Vec<u8>, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    seal_self_message(&guard.store, &guard.user_id, &room_id, &plaintext)
}

pub fn v2_open_self_message(
    handle_id: u64,
    room_id: String,
    blob: Vec<u8>,
) -> Result<Vec<u8>, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    open_self_message(&guard.store, &guard.user_id, &room_id, &blob)
}

// ── Group Sender Keys ──────────────────────────────────────────────────────

pub fn v2_group_ensure_sender_key_json(
    handle_id: u64,
    group_id: String,
    now_ms: i64,
) -> Result<String, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    let skdm = guard.group.ensure_our_sender_key(&group_id, now_ms)?;
    serde_json::to_string(&skdm).map_err(|e| format!("Serialisasi SKDM grup gagal: {e}"))
}

pub fn v2_group_register_skdm_json(
    handle_id: u64,
    skdm_json: String,
    now_ms: i64,
) -> Result<bool, String> {
    let skdm: SkdmPayload = serde_json::from_str(&skdm_json)
        .map_err(|e| format!("Deserialisasi SKDM grup gagal: {e}"))?;
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    guard.group.register_sender_key_state(&skdm, now_ms)
}

pub fn v2_group_encrypt_json(
    handle_id: u64,
    group_id: String,
    plaintext: Vec<u8>,
    now_ms: i64,
) -> Result<String, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    let env = guard
        .group
        .encrypt_group_message(&group_id, &plaintext, now_ms)?;
    serde_json::to_string(&env).map_err(|e| format!("Serialisasi amplop grup gagal: {e}"))
}

pub fn v2_group_decrypt_json(
    handle_id: u64,
    message_id: String,
    envelope_json: String,
    now_ms: i64,
) -> Result<Vec<u8>, String> {
    let req: V2GroupDecryptContextRequest = serde_json::from_str(&envelope_json).map_err(|e| {
        format!(
            "CONTEXT_REQUIRED: v2_group_decrypt_json wajib wrapper V2GroupDecryptContextRequest ({e})"
        )
    })?;
    if req.expected_group_id.trim().is_empty() || req.expected_sender_id.trim().is_empty() {
        return Err(
            "CONTEXT_REQUIRED: expected_group_id dan expected_sender_id tidak boleh kosong"
                .to_string(),
        );
    }
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    guard.group.decrypt_group_message_with_context(
        &message_id,
        Some(&req.expected_group_id),
        Some(&req.expected_sender_id),
        &req.envelope,
        now_ms,
    )
}

pub fn v2_group_sync_members(
    handle_id: u64,
    group_id: String,
    current_members: Vec<String>,
    now_ms: i64,
) -> Result<V2GroupSyncDto, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    let res = guard
        .group
        .sync_group_members(&group_id, &current_members, now_ms)?;
    let new_skdm_json = match res.new_skdm {
        Some(skdm) => Some(
            serde_json::to_string(&skdm).map_err(|e| format!("Serialisasi SKDM baru gagal: {e}"))?,
        ),
        None => None,
    };
    Ok(V2GroupSyncDto {
        rotated: res.rotated,
        new_skdm_json,
        removed_members: res.removed_members,
        added_members: res.added_members,
    })
}

pub fn v2_group_mark_skdm_distributed(
    handle_id: u64,
    group_id: String,
    key_id: u32,
    member_ids: Vec<String>,
) -> Result<(), String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    guard
        .group
        .mark_skdm_distributed(&group_id, key_id, &member_ids)
}

pub fn v2_group_pending_skdm_recipients(
    handle_id: u64,
    group_id: String,
    key_id: u32,
    current_members: Vec<String>,
) -> Result<Vec<String>, String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    guard
        .group
        .pending_skdm_recipients(&group_id, key_id, &current_members)
}

pub fn v2_group_clear(handle_id: u64, group_id: String) -> Result<(), String> {
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    guard.group.clear_group(&group_id)
}

// ── Media MKST v2 ──────────────────────────────────────────────────────────

pub fn v2_encrypt_file_mkst_v2(
    input_path: String,
    output_path: String,
    key_slot_id: u64,
) -> Result<V2MkstEncryptDto, String> {
    let key = Zeroizing::new(memory_guard::with_key(key_slot_id, |k| Ok(*k))?);
    let res = encrypt_file_mkst_v2(Path::new(&input_path), Path::new(&output_path), &key)?;
    Ok(V2MkstEncryptDto {
        ciphertext_hash: res.ciphertext_hash.to_vec(),
        orig_size: res.orig_size,
        padded_plaintext_size: res.padded_plaintext_size,
        wire_size: res.wire_size,
        chunk_count: res.chunk_count,
    })
}

pub fn v2_decrypt_file_mkst_v2(
    input_path: String,
    output_path: String,
    key_slot_id: u64,
    expected_ciphertext_hash: Vec<u8>,
) -> Result<u64, String> {
    let hash_arr = bytes_to_32(&expected_ciphertext_hash, "expected_ciphertext_hash")?;
    let key = Zeroizing::new(memory_guard::with_key(key_slot_id, |k| Ok(*k))?);
    decrypt_file_mkst_v2(
        Path::new(&input_path),
        Path::new(&output_path),
        &key,
        &hash_arr,
    )
}

// ── Call Auth v2 (Gelombang 4) ──────────────────────────────────────────────

pub struct V2VerifiedBundleDto {
    pub user_id: String,
    pub device_id: String,
    pub device_epoch: u64,
    pub bundle_serial: u64,
    pub x25519: Vec<u8>,
    pub ed25519: Vec<u8>,
}

pub struct V2CallSdpPayloadDto {
    pub sender_id: String,
    pub receiver_id: String,
    pub room_id: String,
    pub call_id: String,
    pub call_type: String,
    pub role: u8,
    pub sdp_seq: u64,
    pub bundle_epoch: u64,
    pub bundle_serial: u64,
    pub sdp_sha256: Vec<u8>,
    pub fingerprints: Vec<Vec<u8>>,
    pub identity_ed25519: Vec<u8>,
}

fn call_sdp_dto_to_payload(
    dto: V2CallSdpPayloadDto,
) -> Result<crate::protocol_v2::pq_layer::CallSdpV2Payload, String> {
    let sdp_sha256 = bytes_to_32(&dto.sdp_sha256, "sdp_sha256")?;
    let identity_ed25519 = bytes_to_32(&dto.identity_ed25519, "identity_ed25519")?;
    if dto.fingerprints.is_empty()
        || dto.fingerprints.len() > crate::protocol_v2::pq_layer::CALL_SDP_MAX_FINGERPRINTS
    {
        return Err("Jumlah fingerprint SDP v2 tidak valid".to_string());
    }
    let mut fps = Vec::with_capacity(dto.fingerprints.len());
    for (idx, raw) in dto.fingerprints.iter().enumerate() {
        fps.push(bytes_to_32(raw, &format!("fingerprints[{idx}]"))?);
    }
    Ok(crate::protocol_v2::pq_layer::CallSdpV2Payload {
        sender_id: dto.sender_id,
        receiver_id: dto.receiver_id,
        room_id: dto.room_id,
        call_id: dto.call_id,
        call_type: dto.call_type,
        role: dto.role,
        sdp_seq: dto.sdp_seq,
        bundle_epoch: dto.bundle_epoch,
        bundle_serial: dto.bundle_serial,
        sdp_sha256,
        fingerprints: fps,
        identity_ed25519,
    })
}

pub fn v2_verify_signed_identity_bundle(
    bundle_json: String,
    expected_user_id: String,
    min_expected_epoch: u64,
    min_expected_serial: u64,
) -> Result<V2VerifiedBundleDto, String> {
    let bundle: crate::protocol_v2::pq_layer::StrictSignedIdentityBundle =
        serde_json::from_str(&bundle_json)
            .map_err(|e| format!("Bundle identitas JSON tidak valid: {e}"))?;
    bundle.verify_strict(&expected_user_id, min_expected_epoch, min_expected_serial)?;
    Ok(V2VerifiedBundleDto {
        user_id: bundle.user_id,
        device_id: bundle.device_id,
        device_epoch: bundle.device_epoch,
        bundle_serial: bundle.serial,
        x25519: bundle.identity.x25519.to_vec(),
        ed25519: bundle.identity.ed25519.to_vec(),
    })
}

pub fn v2_sign_call_sdp_v2(
    handle_id: u64,
    payload: V2CallSdpPayloadDto,
) -> Result<Vec<u8>, String> {
    let inner = call_sdp_dto_to_payload(payload)?;
    let handle = get_handle(handle_id)?;
    let guard = lock_handle(&handle)?;
    guard.engine.sign_call_sdp_v2(&inner)
}

pub fn v2_verify_call_sdp_v2(
    payload: V2CallSdpPayloadDto,
    signature: Vec<u8>,
) -> Result<bool, String> {
    let inner = call_sdp_dto_to_payload(payload)?;
    match VodozemacPqEngine::verify_call_sdp_v2(&inner, &signature) {
        Ok(()) => Ok(true),
        Err(_) => Ok(false),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_close_unknown_or_already_closed_handle_is_confirmed_closed() {
        let _lock = memory_guard::TEST_REGISTRY_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        // Handle yang sudah tidak terdaftar (tidak pernah ada, sudah
        // ditutup, atau dikeluarkan close_all/init evict) adalah
        // tertutup terkonfirmasi, bukan belum terkonfirmasi: Dart
        // tidak boleh mengarantina + retry selamanya (C5). `false`
        // hanya untuk handle yang masih terdaftar sesudah batas
        // tunggu clone in-flight.
        assert!(v2_close_engine(u64::MAX - 7));

        let pid = std::process::id();
        let db = std::env::temp_dir().join(format!("mekaar_close_idem_{pid}.redb"));
        let _ = std::fs::remove_file(&db);
        let slot = memory_guard::store_secure_key(vec![0xE1u8; 32]).unwrap();
        let h = v2_init_engine(
            "close-idem".to_string(),
            db.to_string_lossy().to_string(),
            slot,
        )
        .unwrap();
        assert!(v2_close_engine(h));
        // Tutup kedua (retry Dart sesudah close pertama sebenarnya
        // berhasil tetapi hasilnya hilang) tetap terkonfirmasi.
        assert!(v2_close_engine(h));
        memory_guard::zeroize_key(slot);
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn test_lock_mutex_bounded_times_out_instead_of_hanging() {
        let mutex = Mutex::new(7u32);
        {
            let guard = lock_mutex_bounded(&mutex, std::time::Duration::from_millis(50))
                .expect("mutex bebas harus terkunci");
            assert_eq!(*guard, 7);
        }
        let held = mutex.lock().unwrap();
        let started = std::time::Instant::now();
        let err = lock_mutex_bounded(&mutex, std::time::Duration::from_millis(50))
            .expect_err("mutex terpegang harus timeout, bukan menggantung");
        assert!(err.contains("LOCK_HANDLE_TIMEOUT"), "got: {err}");
        assert!(started.elapsed() < std::time::Duration::from_secs(2));
        drop(held);
        // Sesudah lepas, kunci dapat diambil lagi (tidak permanen).
        assert!(lock_mutex_bounded(&mutex, std::time::Duration::from_millis(50)).is_ok());
    }

    #[test]
    fn test_protocol_v2_ffi_end_to_end_roundtrip() {
        let _lock = memory_guard::TEST_REGISTRY_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let pid = std::process::id();
        let a_db = std::env::temp_dir().join(format!("mekaar_ffi_a_{pid}.redb"));
        let b_db = std::env::temp_dir().join(format!("mekaar_ffi_b_{pid}.redb"));
        let _ = std::fs::remove_file(&a_db);
        let _ = std::fs::remove_file(&b_db);

        let a_slot = memory_guard::store_secure_key(vec![0xC1u8; 32]).unwrap();
        let b_slot = memory_guard::store_secure_key(vec![0xC2u8; 32]).unwrap();

        let a_h = v2_init_engine(
            "ffi-alice".to_string(),
            a_db.to_string_lossy().to_string(),
            a_slot,
        )
        .unwrap();
        let b_h = v2_init_engine(
            "ffi-bob".to_string(),
            b_db.to_string_lossy().to_string(),
            b_slot,
        )
        .unwrap();

        // 1:1 roundtrip.
        let a_id = v2_local_identity(a_h).unwrap();
        let b_bundle_raw = v2_export_signed_bundle_json(b_h, "bob-dev".to_string(), 1).unwrap();
        let b_bundle_val: serde_json::Value = serde_json::from_str(&b_bundle_raw).unwrap();
        let a_bundle_raw = v2_export_signed_bundle_json(a_h, "alice-dev".to_string(), 1).unwrap();
        let a_bundle_parsed: SignedPrekeyBundle = serde_json::from_str(&a_bundle_raw).unwrap();
        let a_id_bundle_json =
            serde_json::to_string(&a_bundle_parsed.to_identity_bundle()).unwrap();

        let init_req = serde_json::json!({
            "expected_peer_user_id": "ffi-bob",
            "allow_session_overwrite": false,
            "bundle": b_bundle_val,
        })
        .to_string();
        v2_init_outbound_session(a_h, init_req, false).unwrap();

        let env_raw = v2_encrypt_message_json(
            a_h,
            "ffi-bob".to_string(),
            "room-normal".to_string(),
            b"halo dari FFI".to_vec(),
        )
        .unwrap();
        let env_val: serde_json::Value = serde_json::from_str(&env_raw).unwrap();
        let dec_req = serde_json::json!({
            "expected_room_id": "room-normal",
            "expected_sender_id": "ffi-alice",
            "peer_bundle_json": a_id_bundle_json,
            "envelope": env_val,
        })
        .to_string();
        let pt = v2_decrypt_envelope_json(
            b_h,
            "ffi-msg-1".to_string(),
            "ffi-alice".to_string(),
            a_id.x25519,
            a_id.ed25519,
            dec_req,
        )
        .unwrap();
        assert_eq!(pt, b"halo dari FFI");
        let dm_ack = serde_json::json!({
            "namespace": "dm",
            "peer_user_id": "ffi-alice",
            "room_id": "room-normal",
            "message_id": "ffi-msg-1",
        })
        .to_string();
        assert!(v2_ack_message_persisted(b_h, dm_ack).unwrap());

        // v2-self roundtrip.
        let blob = v2_seal_self_message(a_h, "saved".to_string(), b"catatan".to_vec()).unwrap();
        let opened = v2_open_self_message(a_h, "saved".to_string(), blob).unwrap();
        assert_eq!(opened, b"catatan");

        // Group roundtrip.
        let now = 1_766_244_000_000i64;
        let skdm = v2_group_ensure_sender_key_json(a_h, "ffi-grp".to_string(), now).unwrap();
        assert!(v2_group_register_skdm_json(b_h, skdm, now).unwrap());
        let g_env_raw =
            v2_group_encrypt_json(a_h, "ffi-grp".to_string(), b"halo grup".to_vec(), now + 1)
                .unwrap();
        let g_env_val: serde_json::Value = serde_json::from_str(&g_env_raw).unwrap();
        let g_dec_req = serde_json::json!({
            "expected_group_id": "ffi-grp",
            "expected_sender_id": "ffi-alice",
            "envelope": g_env_val,
        })
        .to_string();
        let g_pt = v2_group_decrypt_json(b_h, "ffi-g-1".to_string(), g_dec_req, now + 2).unwrap();
        assert_eq!(g_pt, b"halo grup");
        let grp_ack = serde_json::json!({
            "namespace": "group",
            "group_id": "ffi-grp",
            "sender_id": "ffi-alice",
            "message_id": "ffi-g-1",
        })
        .to_string();
        assert!(v2_ack_message_persisted(b_h, grp_ack).unwrap());

        assert!(v2_close_engine(a_h));
        assert!(v2_close_engine(b_h));
        memory_guard::zeroize_key(a_slot);
        memory_guard::zeroize_key(b_slot);
        let _ = std::fs::remove_file(&a_db);
        let _ = std::fs::remove_file(&b_db);
    }

    #[test]
    fn test_wave2_ffi_rejects_raw_json_without_context_and_requires_first_contact_bundle() {
        let _lock = memory_guard::TEST_REGISTRY_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let pid = std::process::id();
        let a_db = std::env::temp_dir().join(format!("mekaar_w2_ffi_a_{pid}.redb"));
        let b_db = std::env::temp_dir().join(format!("mekaar_w2_ffi_b_{pid}.redb"));
        let c_db = std::env::temp_dir().join(format!("mekaar_w2_ffi_c_{pid}.redb"));
        let _ = std::fs::remove_file(&a_db);
        let _ = std::fs::remove_file(&b_db);
        let _ = std::fs::remove_file(&c_db);

        let a_slot = memory_guard::store_secure_key(vec![0xD1u8; 32]).unwrap();
        let b_slot = memory_guard::store_secure_key(vec![0xD2u8; 32]).unwrap();
        let c_slot = memory_guard::store_secure_key(vec![0xD3u8; 32]).unwrap();

        let a_h = v2_init_engine("w2-alice".to_string(), a_db.to_string_lossy().to_string(), a_slot).unwrap();
        let b_h = v2_init_engine("w2-bob".to_string(), b_db.to_string_lossy().to_string(), b_slot).unwrap();
        let c_h = v2_init_engine("w2-charlie".to_string(), c_db.to_string_lossy().to_string(), c_slot).unwrap();

        let a_id = v2_local_identity(a_h).unwrap();
        let b_bundle_raw = v2_export_signed_bundle_json(b_h, "b-dev".to_string(), 1).unwrap();
        let b_bundle_val: serde_json::Value = serde_json::from_str(&b_bundle_raw).unwrap();
        let a_bundle_raw = v2_export_signed_bundle_json(a_h, "a-dev".to_string(), 1).unwrap();
        let a_bundle_parsed: SignedPrekeyBundle = serde_json::from_str(&a_bundle_raw).unwrap();
        let a_id_bundle_json =
            serde_json::to_string(&a_bundle_parsed.to_identity_bundle()).unwrap();
        let c_bundle_raw = v2_export_signed_bundle_json(c_h, "c-dev".to_string(), 1).unwrap();
        let c_bundle_parsed: SignedPrekeyBundle = serde_json::from_str(&c_bundle_raw).unwrap();
        let c_id_bundle_json =
            serde_json::to_string(&c_bundle_parsed.to_identity_bundle()).unwrap();

        // 1. JSON mentah SignedPrekeyBundle ditolak oleh v2_init_outbound_session.
        let raw_init_err = v2_init_outbound_session(a_h, b_bundle_raw.clone(), false).unwrap_err();
        assert!(raw_init_err.contains("CONTEXT_REQUIRED"), "got: {raw_init_err}");

        // Wrapper sah berhasil menginisiasi sesi.
        let init_ok = serde_json::json!({
            "expected_peer_user_id": "w2-bob",
            "allow_session_overwrite": false,
            "bundle": b_bundle_val,
        })
        .to_string();
        assert!(!v2_init_outbound_session(a_h, init_ok, false).unwrap());

        // Pisahkan konsen via FFI: allow_identity_change=true tetap tidak boleh timpa sesi tanpa allow_session_overwrite=true.
        let b_bundle_raw_2 = v2_export_signed_bundle_json(b_h, "b-dev".to_string(), 1).unwrap();
        let b_bundle_val_2: serde_json::Value = serde_json::from_str(&b_bundle_raw_2).unwrap();
        let init_no_overwrite = serde_json::json!({
            "expected_peer_user_id": "w2-bob",
            "allow_session_overwrite": false,
            "bundle": b_bundle_val_2.clone(),
        })
        .to_string();
        let ow_err = v2_init_outbound_session(a_h, init_no_overwrite, true).unwrap_err();
        assert!(ow_err.contains("SESSION_ALREADY_EXISTS"), "got: {ow_err}");

        let init_with_overwrite = serde_json::json!({
            "expected_peer_user_id": "w2-bob",
            "allow_session_overwrite": true,
            "bundle": b_bundle_val_2,
        })
        .to_string();
        assert!(!v2_init_outbound_session(a_h, init_with_overwrite, false).unwrap());

        // 2. JSON mentah V2WireEnvelope ditolak oleh v2_decrypt_envelope_json.
        let env1_raw = v2_encrypt_message_json(
            a_h,
            "w2-bob".to_string(),
            "room-normal".to_string(),
            b"pesan-1".to_vec(),
        )
        .unwrap();
        let env2_raw = v2_encrypt_message_json(
            a_h,
            "w2-bob".to_string(),
            "room-normal".to_string(),
            b"pesan-2".to_vec(),
        )
        .unwrap();
        let env1_val: serde_json::Value = serde_json::from_str(&env1_raw).unwrap();
        let env2_val: serde_json::Value = serde_json::from_str(&env2_raw).unwrap();

        let raw_dec_err = v2_decrypt_envelope_json(
            b_h,
            "w2-m1".to_string(),
            "w2-alice".to_string(),
            a_id.x25519.clone(),
            a_id.ed25519.clone(),
            env1_raw,
        )
        .unwrap_err();
        assert!(raw_dec_err.contains("CONTEXT_REQUIRED"), "got: {raw_dec_err}");

        // 3. Redirect lintas ruang & lintas pengirim ditolak.
        let cross_room = serde_json::json!({
            "expected_room_id": "room-guardian",
            "expected_sender_id": "w2-alice",
            "peer_bundle_json": a_id_bundle_json,
            "envelope": env1_val.clone(),
        })
        .to_string();
        let room_err = v2_decrypt_envelope_json(
            b_h,
            "w2-m1".to_string(),
            "w2-alice".to_string(),
            a_id.x25519.clone(),
            a_id.ed25519.clone(),
            cross_room,
        )
        .unwrap_err();
        assert!(room_err.contains("ROOM_ID_MISMATCH"), "got: {room_err}");

        let cross_sender = serde_json::json!({
            "expected_room_id": "room-normal",
            "expected_sender_id": "w2-charlie",
            "peer_bundle_json": a_id_bundle_json,
            "envelope": env1_val.clone(),
        })
        .to_string();
        let sender_err = v2_decrypt_envelope_json(
            b_h,
            "w2-m1".to_string(),
            "w2-alice".to_string(),
            a_id.x25519.clone(),
            a_id.ed25519.clone(),
            cross_sender,
        )
        .unwrap_err();
        assert!(sender_err.contains("SENDER_ID_MISMATCH"), "got: {sender_err}");

        // 4. Kontak pertama tanpa peer_bundle_json ditolak; dengan bundle salah user ditolak.
        let missing_bundle = serde_json::json!({
            "expected_room_id": "room-normal",
            "expected_sender_id": "w2-alice",
            "envelope": env1_val.clone(),
        })
        .to_string();
        let mb_err = v2_decrypt_envelope_json(
            b_h,
            "w2-m1".to_string(),
            "w2-alice".to_string(),
            a_id.x25519.clone(),
            a_id.ed25519.clone(),
            missing_bundle,
        )
        .unwrap_err();
        assert!(mb_err.contains("PEER_BUNDLE_REQUIRED"), "got: {mb_err}");

        let wrong_bundle = serde_json::json!({
            "expected_room_id": "room-normal",
            "expected_sender_id": "w2-alice",
            "peer_bundle_json": c_id_bundle_json,
            "envelope": env1_val.clone(),
        })
        .to_string();
        let wb_err = v2_decrypt_envelope_json(
            b_h,
            "w2-m1".to_string(),
            "w2-alice".to_string(),
            a_id.x25519.clone(),
            a_id.ed25519.clone(),
            wrong_bundle,
        )
        .unwrap_err();
        assert!(
            wb_err.contains("user_id bundle") || wb_err.contains("PEER_IDENTITY_BUNDLE_MISMATCH"),
            "got: {wb_err}"
        );

        let mut forged_id = a_bundle_parsed.to_identity_bundle();
        forged_id.signature[0] ^= 0x01;
        let forged_bundle = serde_json::json!({
            "expected_room_id": "room-normal",
            "expected_sender_id": "w2-alice",
            "peer_bundle_json": serde_json::to_string(&forged_id).unwrap(),
            "envelope": env1_val.clone(),
        })
        .to_string();
        assert!(v2_decrypt_envelope_json(
            b_h,
            "w2-m1".to_string(),
            "w2-alice".to_string(),
            a_id.x25519.clone(),
            a_id.ed25519.clone(),
            forged_bundle,
        )
        .is_err());

        // Kontak pertama dengan SignedIdentityBundle sah berhasil tanpa OTK.
        let valid_first = serde_json::json!({
            "expected_room_id": "room-normal",
            "expected_sender_id": "w2-alice",
            "peer_bundle_json": a_id_bundle_json,
            "envelope": env1_val,
        })
        .to_string();
        assert_eq!(
            v2_decrypt_envelope_json(
                b_h,
                "w2-m1".to_string(),
                "w2-alice".to_string(),
                a_id.x25519.clone(),
                a_id.ed25519.clone(),
                valid_first,
            )
            .unwrap(),
            b"pesan-1"
        );

        // Pesan berikutnya sesudah sesi terbentuk berjalan walau peer_bundle_json tidak dikirim.
        let valid_second = serde_json::json!({
            "expected_room_id": "room-normal",
            "expected_sender_id": "w2-alice",
            "envelope": env2_val,
        })
        .to_string();
        assert_eq!(
            v2_decrypt_envelope_json(
                b_h,
                "w2-m2".to_string(),
                "w2-alice".to_string(),
                a_id.x25519,
                a_id.ed25519,
                valid_second,
            )
            .unwrap(),
            b"pesan-2"
        );

        // 5. Ack mentah tanpa namespace ditolak.
        let bare_ack_err = v2_ack_message_persisted(b_h, "w2-m1".to_string()).unwrap_err();
        assert!(bare_ack_err.contains("ACK_NAMESPACE_REQUIRED"), "got: {bare_ack_err}");

        // 6. Group decrypt mentah / lintas grup / lintas pengirim ditolak.
        let now = 1_766_244_000_000i64;
        let skdm = v2_group_ensure_sender_key_json(a_h, "grp-ok".to_string(), now).unwrap();
        assert!(v2_group_register_skdm_json(b_h, skdm, now).unwrap());
        let g_env_raw =
            v2_group_encrypt_json(a_h, "grp-ok".to_string(), b"grp-hi".to_vec(), now + 1).unwrap();
        let g_env_val: serde_json::Value = serde_json::from_str(&g_env_raw).unwrap();
        let raw_g_err =
            v2_group_decrypt_json(b_h, "w2-g1".to_string(), g_env_raw, now + 2).unwrap_err();
        assert!(raw_g_err.contains("CONTEXT_REQUIRED"), "got: {raw_g_err}");

        let wrong_grp = serde_json::json!({
            "expected_group_id": "grp-other",
            "expected_sender_id": "w2-alice",
            "envelope": g_env_val.clone(),
        })
        .to_string();
        let grp_err = v2_group_decrypt_json(b_h, "w2-g1".to_string(), wrong_grp, now + 2).unwrap_err();
        assert!(grp_err.contains("GROUP_ID_MISMATCH"), "got: {grp_err}");

        let wrong_grp_sender = serde_json::json!({
            "expected_group_id": "grp-ok",
            "expected_sender_id": "w2-charlie",
            "envelope": g_env_val,
        })
        .to_string();
        let gs_err =
            v2_group_decrypt_json(b_h, "w2-g1".to_string(), wrong_grp_sender, now + 2).unwrap_err();
        assert!(gs_err.contains("SENDER_ID_MISMATCH"), "got: {gs_err}");

        assert!(v2_close_engine(a_h));
        assert!(v2_close_engine(b_h));
        assert!(v2_close_engine(c_h));
        memory_guard::zeroize_key(a_slot);
        memory_guard::zeroize_key(b_slot);
        memory_guard::zeroize_key(c_slot);
        let _ = std::fs::remove_file(&a_db);
        let _ = std::fs::remove_file(&b_db);
        let _ = std::fs::remove_file(&c_db);
    }

    #[test]
    fn test_caveat_w2_list_pending_staged_returns_distinct_dm_and_group_keys_for_same_message_id() {
        let _lock = memory_guard::TEST_REGISTRY_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let pid = std::process::id();
        let a_db = std::env::temp_dir().join(format!("mekaar_cw2_a_{pid}.redb"));
        let b_db = std::env::temp_dir().join(format!("mekaar_cw2_b_{pid}.redb"));
        let _ = std::fs::remove_file(&a_db);
        let _ = std::fs::remove_file(&b_db);

        let a_slot = memory_guard::store_secure_key(vec![0x31u8; 32]).unwrap();
        let b_slot = memory_guard::store_secure_key(vec![0x32u8; 32]).unwrap();
        let a_h = v2_init_engine("cw2-alice".to_string(), a_db.to_string_lossy().to_string(), a_slot).unwrap();
        let b_h = v2_init_engine("cw2-bob".to_string(), b_db.to_string_lossy().to_string(), b_slot).unwrap();

        let a_id = v2_local_identity(a_h).unwrap();
        let b_bundle_raw = v2_export_signed_bundle_json(b_h, "b-dev".to_string(), 1).unwrap();
        let b_bundle_val: serde_json::Value = serde_json::from_str(&b_bundle_raw).unwrap();
        let a_bundle_raw = v2_export_signed_bundle_json(a_h, "a-dev".to_string(), 1).unwrap();
        let a_bundle_parsed: SignedPrekeyBundle = serde_json::from_str(&a_bundle_raw).unwrap();
        let a_id_bundle_json = serde_json::to_string(&a_bundle_parsed.to_identity_bundle()).unwrap();

        let init_a = serde_json::json!({
            "expected_peer_user_id": "cw2-bob",
            "allow_session_overwrite": false,
            "bundle": b_bundle_val,
        })
        .to_string();
        assert!(!v2_init_outbound_session(a_h, init_a, false).unwrap());

        let dm_env_raw = v2_encrypt_message_json(
            a_h,
            "cw2-bob".to_string(),
            "room:dm%1".to_string(),
            b"dm-dup-payload".to_vec(),
        )
        .unwrap();
        let dm_env_val: serde_json::Value = serde_json::from_str(&dm_env_raw).unwrap();
        let dm_ctx = serde_json::json!({
            "expected_room_id": "room:dm%1",
            "expected_sender_id": "cw2-alice",
            "peer_bundle_json": a_id_bundle_json,
            "envelope": dm_env_val,
        })
        .to_string();
        assert_eq!(
            v2_decrypt_envelope_json(
                b_h,
                "dup-1".to_string(),
                "cw2-alice".to_string(),
                a_id.x25519,
                a_id.ed25519,
                dm_ctx,
            )
            .unwrap(),
            b"dm-dup-payload"
        );

        let now = 1_766_244_000_000i64;
        let skdm = v2_group_ensure_sender_key_json(a_h, "grp:1%a".to_string(), now).unwrap();
        assert!(v2_group_register_skdm_json(b_h, skdm, now).unwrap());
        let grp_env_raw =
            v2_group_encrypt_json(a_h, "grp:1%a".to_string(), b"grp-dup-payload".to_vec(), now + 1)
                .unwrap();
        let grp_env_val: serde_json::Value = serde_json::from_str(&grp_env_raw).unwrap();
        let grp_ctx = serde_json::json!({
            "expected_group_id": "grp:1%a",
            "expected_sender_id": "cw2-alice",
            "envelope": grp_env_val,
        })
        .to_string();
        assert_eq!(
            v2_group_decrypt_json(b_h, "dup-1".to_string(), grp_ctx, now + 2).unwrap(),
            b"grp-dup-payload"
        );

        let pending = v2_list_pending_staged(b_h).unwrap();
        let expected_dm = "dm:cw2-bob:cw2-alice:room%3Adm%251:dup-1".to_string();
        let expected_grp = "grp:cw2-bob:grp%3A1%25a:cw2-alice:dup-1".to_string();
        assert_eq!(pending.len(), 2, "pending harus memuat DM & grup terpisah: {pending:?}");
        assert_eq!(pending, vec![expected_dm.clone(), expected_grp.clone()]);

        // Ack DM hanya menghapus entri DM; entri grup tetap ada.
        let dm_ack = serde_json::json!({
            "namespace": "dm",
            "peer_user_id": "cw2-alice",
            "room_id": "room:dm%1",
            "message_id": "dup-1",
        })
        .to_string();
        assert!(v2_ack_message_persisted(b_h, dm_ack).unwrap());
        assert_eq!(v2_list_pending_staged(b_h).unwrap(), vec![expected_grp]);

        // Ack grup mengosongkan daftar pending.
        let grp_ack = serde_json::json!({
            "namespace": "group",
            "group_id": "grp:1%a",
            "sender_id": "cw2-alice",
            "message_id": "dup-1",
        })
        .to_string();
        assert!(v2_ack_message_persisted(b_h, grp_ack).unwrap());
        assert!(v2_list_pending_staged(b_h).unwrap().is_empty());

        assert!(v2_close_engine(a_h));
        assert!(v2_close_engine(b_h));
        memory_guard::zeroize_key(a_slot);
        memory_guard::zeroize_key(b_slot);
        let _ = std::fs::remove_file(&a_db);
        let _ = std::fs::remove_file(&b_db);
    }

    #[test]
    fn v2_init_engine_evicts_orphaned_handle_on_same_db_path() {
        let pid = std::process::id();
        let db = std::env::temp_dir().join(format!("mekaar_evict_orphan_{pid}.redb"));
        let _ = std::fs::remove_file(&db);

        let slot1 = memory_guard::store_secure_key(vec![0x31u8; 32]).unwrap();
        let h1 = v2_init_engine(
            "orphan-user".to_string(),
            db.to_string_lossy().to_string(),
            slot1,
        )
        .unwrap();
        assert!(v2_local_identity(h1).is_ok());

        // Simulasikan recreate Activity/isolate Dart: v2_init_engine dipanggil ulang
        // pada db_path yang sama tanpa sempat memanggil v2_close_engine(h1).
        let slot2 = memory_guard::store_secure_key(vec![0x31u8; 32]).unwrap();
        let h2 = v2_init_engine(
            "orphan-user".to_string(),
            db.to_string_lossy().to_string(),
            slot2,
        )
        .expect("v2_init_engine wajib meng-evict handle lama di db_path sama");
        assert_ne!(h1, h2);
        assert!(
            v2_local_identity(h1).is_err(),
            "handle lama harus sudah dicabut dari ENGINE_REGISTRY"
        );
        assert!(v2_local_identity(h2).is_ok());

        assert!(v2_close_engine(h2));
        memory_guard::zeroize_key(slot1);
        memory_guard::zeroize_key(slot2);
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn v2_init_engine_waits_for_clone_before_evicting_registry_handle() {
        let pid = std::process::id();
        let db = std::env::temp_dir().join(format!("mekaar_evict_clone_{pid}.redb"));
        let _ = std::fs::remove_file(&db);

        let slot1 = memory_guard::store_secure_key(vec![0x32u8; 32]).unwrap();
        let h1 = v2_init_engine(
            "clone-user".to_string(),
            db.to_string_lossy().to_string(),
            slot1,
        )
        .unwrap();

        // Clone in-flight ditahan lebih lama dari batas lama 500ms.
        let held_clone = get_handle(h1).unwrap();
        let db_path = db.to_string_lossy().to_string();
        let slot2 = memory_guard::store_secure_key(vec![0x32u8; 32]).unwrap();
        let init_thread = std::thread::spawn(move || {
            v2_init_engine("clone-user".to_string(), db_path, slot2)
        });
        std::thread::sleep(std::time::Duration::from_millis(700));
        // Selagi clone ditahan, handle lama masih terdaftar di registry.
        assert!(
            lock_engine_registry().contains_key(&h1),
            "handle tidak boleh keluar registry sebelum clone lepas"
        );
        drop(held_clone);
        let h2 = init_thread
            .join()
            .unwrap()
            .expect("init wajib berhasil sesudah clone lepas");
        assert_ne!(h1, h2);
        assert!(v2_local_identity(h2).is_ok());

        assert!(v2_close_engine(h2));
        memory_guard::zeroize_key(slot1);
        memory_guard::zeroize_key(slot2);
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn v2_init_engine_wrong_key_or_user_does_not_evict_healthy_handle() {
        let pid = std::process::id();
        let db = std::env::temp_dir().join(format!("mekaar_no_evict_mismatch_{pid}.redb"));
        let _ = std::fs::remove_file(&db);

        let slot_good = memory_guard::store_secure_key(vec![0x44u8; 32]).unwrap();
        let h_good = v2_init_engine(
            "healthy-user".to_string(),
            db.to_string_lossy().to_string(),
            slot_good,
        )
        .unwrap();

        let slot_bad = memory_guard::store_secure_key(vec![0x55u8; 32]).unwrap();
        let err_key = v2_init_engine(
            "healthy-user".to_string(),
            db.to_string_lossy().to_string(),
            slot_bad,
        )
        .unwrap_err();
        assert!(
            err_key.contains("REDB_HANDLE_AUTH_MISMATCH"),
            "error tak terduga: {err_key}"
        );
        assert!(
            v2_local_identity(h_good).is_ok(),
            "handle sehat tidak boleh di-evict oleh master key salah"
        );

        let err_user = v2_init_engine(
            "other-user".to_string(),
            db.to_string_lossy().to_string(),
            slot_good,
        )
        .unwrap_err();
        assert!(
            err_user.contains("REDB_HANDLE_AUTH_MISMATCH"),
            "error tak terduga: {err_user}"
        );
        assert!(
            v2_local_identity(h_good).is_ok(),
            "handle sehat tidak boleh di-evict oleh user_id salah"
        );

        assert!(v2_close_engine(h_good));
        memory_guard::zeroize_key(slot_good);
        memory_guard::zeroize_key(slot_bad);
        let _ = std::fs::remove_file(&db);
    }
}
