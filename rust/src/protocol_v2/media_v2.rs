//! Prototipe `MKST` v2 streaming cipher + kontrak `messages.media_url` (Gerbang 6).
//!
//! Format wire `MKST` v2 (streaming, konstan RAM tanpa memuat seluruh berkas):
//! - Header 21 byte: `b"MKST"` (4B) || `version = 2u8` (1B) || `nonce_prefix` (16B acak).
//! - Record per chunk (maks plaintext 64 KiB):
//!   `padded_ct_len (u32 BE)` || `real_len (u32 BE)` || `is_last (u8)` || `ciphertext (padded_pt_len + 16B tag)`.
//! - `XNonce = [nonce_prefix (16B) || chunk_index (u64 BE)]`.
//! - `AAD = [b"MKST" || 2u8 || chunk_index (u64 BE) || is_last (1B) || real_len (u32 BE) || padded_pt_len (u32 BE)]`.
//! - Pada chunk terakhir (`is_last = 1`), plaintext dipad dengan nol sampai kelipatan
//!   16 KiB (minimum 16 KiB, termasuk berkas 0 byte).
//! - `ciphertext_hash` adalah SHA-256 streaming atas seluruh byte wire (header + semua
//!   record chunk). Dekripsi bersifat *fail-closed*: bila hash, MAC, padding, atau batas
//!   stream gagal, berkas keluaran parsial selalu dihapus.

use std::fs::File;
use std::io::{BufReader, BufWriter, Read, Write};
use std::path::Path;

use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    XChaCha20Poly1305, XNonce,
};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub(crate) const MKST_MAGIC: &[u8; 4] = b"MKST";
pub(crate) const MKST_V2_VERSION: u8 = 2;
pub(crate) const MKST_V2_CHUNK_SIZE: usize = 64 * 1024;
pub(crate) const MKST_V2_PADDING_BLOCK: usize = 16 * 1024;
pub(crate) const AEAD_TAG_LEN: usize = 16;

const HEADER_LEN: usize = 4 + 1 + 16;
const CHUNK_META_LEN: usize = 4 + 4 + 1;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct MkstV2EncryptResult {
    pub ciphertext_hash: [u8; 32],
    pub orig_size: u64,
    pub padded_plaintext_size: u64,
    pub wire_size: u64,
    pub chunk_count: u64,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub(crate) struct MediaAttachmentV2 {
    pub media_url: String,
    pub object_name: String,
    pub media_key: [u8; 32],
    pub ciphertext_hash: [u8; 32],
    pub cipher_format: String,
    pub orig_size: u64,
    pub mime: String,
    pub file_name: String,
}

pub(crate) fn v2_media_object_name(uuid: &str) -> String {
    format!("blobs/{uuid}.bin")
}

pub(crate) fn v2_media_url(storage_base: &str, uuid: &str) -> String {
    let base = storage_base.trim_end_matches('/');
    format!("{base}/chat-media/blobs/{uuid}.bin")
}

/// Memverifikasi predikat RLS pada `supabase/migrations/128_private_chat_media_bucket.sql`:
/// `strpos(m.media_url, '/chat-media/' || p_object_name) > 0`.
pub(crate) fn matches_migration_128_rls(media_url: &str, object_name: &str) -> bool {
    let needle = format!("/chat-media/{object_name}");
    media_url.contains(&needle)
}

fn padded_len_for_last_chunk(real_len: usize) -> usize {
    if real_len == 0 {
        return MKST_V2_PADDING_BLOCK;
    }
    let rem = real_len % MKST_V2_PADDING_BLOCK;
    if rem == 0 {
        real_len
    } else {
        real_len + (MKST_V2_PADDING_BLOCK - rem)
    }
}

fn build_chunk_nonce(nonce_prefix: &[u8; 16], chunk_index: u64) -> XNonce {
    let mut nonce = [0u8; 24];
    nonce[..16].copy_from_slice(nonce_prefix);
    nonce[16..].copy_from_slice(&chunk_index.to_be_bytes());
    *XNonce::from_slice(&nonce)
}

fn build_chunk_aad(
    chunk_index: u64,
    is_last: u8,
    real_len: u32,
    padded_pt_len: u32,
) -> [u8; 22] {
    let mut aad = [0u8; 22];
    aad[0..4].copy_from_slice(MKST_MAGIC);
    aad[4] = MKST_V2_VERSION;
    aad[5..13].copy_from_slice(&chunk_index.to_be_bytes());
    aad[13] = is_last;
    aad[14..18].copy_from_slice(&real_len.to_be_bytes());
    aad[18..22].copy_from_slice(&padded_pt_len.to_be_bytes());
    aad
}

fn read_chunk_full<R: Read>(reader: &mut R, buf: &mut [u8]) -> Result<usize, String> {
    let mut filled = 0usize;
    while filled < buf.len() {
        match reader.read(&mut buf[filled..]) {
            Ok(0) => break,
            Ok(n) => filled += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(format!("Gagal membaca stream input MKST v2: {e}")),
        }
    }
    Ok(filled)
}

fn ct_eq_32(a: &[u8; 32], b: &[u8; 32]) -> bool {
    let mut diff = 0u8;
    for i in 0..32 {
        diff |= a[i] ^ b[i];
    }
    diff == 0
}

pub(crate) fn encrypt_file_mkst_v2(
    input_path: &Path,
    output_path: &Path,
    key: &[u8; 32],
) -> Result<MkstV2EncryptResult, String> {
    let result = encrypt_file_mkst_v2_inner(input_path, output_path, key);
    if result.is_err() {
        let _ = std::fs::remove_file(output_path);
    }
    result
}

fn encrypt_file_mkst_v2_inner(
    input_path: &Path,
    output_path: &Path,
    key: &[u8; 32],
) -> Result<MkstV2EncryptResult, String> {
    let input_file =
        File::open(input_path).map_err(|e| format!("Gagal membuka file input MKST v2: {e}"))?;
    let output_file =
        File::create(output_path).map_err(|e| format!("Gagal membuat file output MKST v2: {e}"))?;

    let mut reader = BufReader::with_capacity(MKST_V2_CHUNK_SIZE, input_file);
    let mut writer = BufWriter::with_capacity(MKST_V2_CHUNK_SIZE + 64, output_file);
    let cipher = XChaCha20Poly1305::new(key.into());

    let mut nonce_prefix = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut nonce_prefix);

    let mut header = [0u8; HEADER_LEN];
    header[0..4].copy_from_slice(MKST_MAGIC);
    header[4] = MKST_V2_VERSION;
    header[5..21].copy_from_slice(&nonce_prefix);

    let mut hasher = Sha256::new();
    writer
        .write_all(&header)
        .map_err(|e| format!("Gagal menulis header MKST v2: {e}"))?;
    hasher.update(header);

    let mut wire_size: u64 = HEADER_LEN as u64;
    let mut orig_size: u64 = 0;
    let mut padded_plaintext_size: u64 = 0;
    let mut chunk_count: u64 = 0;

    let mut current_buf = zeroize::Zeroizing::new(vec![0u8; MKST_V2_CHUNK_SIZE]);
    let mut next_buf = zeroize::Zeroizing::new(vec![0u8; MKST_V2_CHUNK_SIZE]);
    let mut current_len = read_chunk_full(&mut reader, &mut current_buf)?;

    loop {
        let next_len = if current_len == MKST_V2_CHUNK_SIZE {
            read_chunk_full(&mut reader, &mut next_buf)?
        } else {
            0
        };
        let is_last: u8 = if next_len == 0 { 1 } else { 0 };
        let real_len = current_len;
        let padded_pt_len = if is_last == 1 {
            padded_len_for_last_chunk(real_len)
        } else {
            MKST_V2_CHUNK_SIZE
        };

        // Nol-kan area padding bila chunk terakhir diperpanjang.
        if padded_pt_len > real_len {
            current_buf[real_len..padded_pt_len].fill(0);
        }

        let nonce = build_chunk_nonce(&nonce_prefix, chunk_count);
        let aad = build_chunk_aad(chunk_count, is_last, real_len as u32, padded_pt_len as u32);
        let ciphertext = cipher
            .encrypt(
                &nonce,
                Payload {
                    msg: &current_buf[..padded_pt_len],
                    aad: &aad,
                },
            )
            .map_err(|_| "Gagal mengenkripsi chunk MKST v2".to_string())?;

        let padded_ct_len = ciphertext.len() as u32;
        let mut meta = [0u8; CHUNK_META_LEN];
        meta[0..4].copy_from_slice(&padded_ct_len.to_be_bytes());
        meta[4..8].copy_from_slice(&(real_len as u32).to_be_bytes());
        meta[8] = is_last;

        writer
            .write_all(&meta)
            .map_err(|e| format!("Gagal menulis metadata chunk MKST v2: {e}"))?;
        writer
            .write_all(&ciphertext)
            .map_err(|e| format!("Gagal menulis ciphertext chunk MKST v2: {e}"))?;

        hasher.update(meta);
        hasher.update(&ciphertext);

        orig_size = orig_size
            .checked_add(real_len as u64)
            .ok_or_else(|| "Overflow orig_size MKST v2".to_string())?;
        padded_plaintext_size = padded_plaintext_size
            .checked_add(padded_pt_len as u64)
            .ok_or_else(|| "Overflow padded_plaintext_size MKST v2".to_string())?;
        wire_size = wire_size
            .checked_add(
                (CHUNK_META_LEN as u64)
                    .checked_add(ciphertext.len() as u64)
                    .ok_or_else(|| "Overflow chunk wire_size MKST v2".to_string())?,
            )
            .ok_or_else(|| "Overflow wire_size MKST v2".to_string())?;
        chunk_count = chunk_count
            .checked_add(1)
            .ok_or_else(|| "Overflow chunk_count MKST v2".to_string())?;

        if is_last == 1 {
            break;
        }
        std::mem::swap(&mut current_buf, &mut next_buf);
        current_len = next_len;
    }

    writer
        .flush()
        .map_err(|e| format!("Gagal flush output MKST v2: {e}"))?;

    let digest = hasher.finalize();
    let mut ciphertext_hash = [0u8; 32];
    ciphertext_hash.copy_from_slice(&digest);

    Ok(MkstV2EncryptResult {
        ciphertext_hash,
        orig_size,
        padded_plaintext_size,
        wire_size,
        chunk_count,
    })
}

pub(crate) fn decrypt_file_mkst_v2(
    input_path: &Path,
    output_path: &Path,
    key: &[u8; 32],
    expected_ciphertext_hash: &[u8; 32],
) -> Result<u64, String> {
    let result = decrypt_file_mkst_v2_inner(input_path, output_path, key, expected_ciphertext_hash);
    if result.is_err() {
        let _ = std::fs::remove_file(output_path);
    }
    result
}

fn decrypt_file_mkst_v2_inner(
    input_path: &Path,
    output_path: &Path,
    key: &[u8; 32],
    expected_ciphertext_hash: &[u8; 32],
) -> Result<u64, String> {
    let input_file =
        File::open(input_path).map_err(|e| format!("Gagal membuka file input MKST v2: {e}"))?;
    let output_file =
        File::create(output_path).map_err(|e| format!("Gagal membuat file output MKST v2: {e}"))?;

    let mut reader = BufReader::with_capacity(MKST_V2_CHUNK_SIZE + 64, input_file);
    let mut writer = BufWriter::with_capacity(MKST_V2_CHUNK_SIZE, output_file);
    let cipher = XChaCha20Poly1305::new(key.into());
    let mut hasher = Sha256::new();

    let mut header = [0u8; HEADER_LEN];
    let header_read = read_chunk_full(&mut reader, &mut header)?;
    if header_read != HEADER_LEN {
        return Err("Header MKST v2 terpotong".to_string());
    }
    if &header[0..4] != MKST_MAGIC {
        return Err("Magic header MKST v2 tidak valid".to_string());
    }
    if header[4] != MKST_V2_VERSION {
        return Err(format!("Versi MKST tidak didukung: {}", header[4]));
    }
    hasher.update(header);

    let mut nonce_prefix = [0u8; 16];
    nonce_prefix.copy_from_slice(&header[5..21]);

    let mut chunk_index: u64 = 0;
    let mut total_written: u64 = 0;
    let mut saw_last = false;
    let mut meta = [0u8; CHUNK_META_LEN];
    let mut ct_buf = vec![0u8; MKST_V2_CHUNK_SIZE + AEAD_TAG_LEN];

    loop {
        let meta_read = read_chunk_full(&mut reader, &mut meta)?;
        if meta_read == 0 {
            if !saw_last {
                return Err("Stream MKST v2 terpotong sebelum chunk terakhir".to_string());
            }
            break;
        }
        if saw_last {
            return Err("Ditemukan byte tambahan setelah chunk terakhir MKST v2".to_string());
        }
        if meta_read != CHUNK_META_LEN {
            return Err("Metadata chunk MKST v2 terpotong".to_string());
        }
        hasher.update(meta);

        let padded_ct_len = u32::from_be_bytes([meta[0], meta[1], meta[2], meta[3]]) as usize;
        let real_len = u32::from_be_bytes([meta[4], meta[5], meta[6], meta[7]]) as usize;
        let is_last = meta[8];

        if is_last != 0 && is_last != 1 {
            return Err(format!("Flag is_last MKST v2 tidak valid: {is_last}"));
        }
        if padded_ct_len < AEAD_TAG_LEN {
            return Err("Panjang ciphertext chunk MKST v2 terlalu pendek".to_string());
        }
        let padded_pt_len = padded_ct_len - AEAD_TAG_LEN;
        if padded_pt_len < MKST_V2_PADDING_BLOCK
            || padded_pt_len > MKST_V2_CHUNK_SIZE
            || padded_pt_len % MKST_V2_PADDING_BLOCK != 0
        {
            return Err(format!(
                "Ukuran blok padding MKST v2 tidak valid: {padded_pt_len}"
            ));
        }
        if real_len > padded_pt_len {
            return Err("real_len melebihi panjang chunk padded MKST v2".to_string());
        }
        if is_last == 0 && (real_len != MKST_V2_CHUNK_SIZE || padded_pt_len != MKST_V2_CHUNK_SIZE) {
            return Err("Chunk non-terakhir MKST v2 wajib berukuran penuh 64 KiB".to_string());
        }

        let ct_read = read_chunk_full(&mut reader, &mut ct_buf[..padded_ct_len])?;
        if ct_read != padded_ct_len {
            return Err("Payload chunk MKST v2 terpotong".to_string());
        }
        hasher.update(&ct_buf[..padded_ct_len]);

        let nonce = build_chunk_nonce(&nonce_prefix, chunk_index);
        let aad = build_chunk_aad(chunk_index, is_last, real_len as u32, padded_pt_len as u32);
        let plaintext = zeroize::Zeroizing::new(
            cipher
                .decrypt(
                    &nonce,
                    Payload {
                        msg: &ct_buf[..padded_ct_len],
                        aad: &aad,
                    },
                )
                .map_err(|_| format!("Autentikasi AEAD gagal pada chunk MKST v2 ke-{chunk_index}"))?,
        );

        if plaintext.len() != padded_pt_len {
            return Err("Panjang plaintext hasil dekripsi tidak cocok".to_string());
        }
        if plaintext[real_len..].iter().any(|&b| b != 0) {
            return Err("Byte padding MKST v2 tidak nol".to_string());
        }

        writer
            .write_all(&plaintext[..real_len])
            .map_err(|e| format!("Gagal menulis plaintext output MKST v2: {e}"))?;

        total_written = total_written
            .checked_add(real_len as u64)
            .ok_or_else(|| "Overflow total_written MKST v2".to_string())?;
        chunk_index = chunk_index
            .checked_add(1)
            .ok_or_else(|| "Overflow chunk_index dekripsi MKST v2".to_string())?;
        if is_last == 1 {
            saw_last = true;
        }
    }

    writer
        .flush()
        .map_err(|e| format!("Gagal flush plaintext output MKST v2: {e}"))?;
    drop(writer);

    let digest = hasher.finalize();
    let mut actual_hash = [0u8; 32];
    actual_hash.copy_from_slice(&digest);
    if !ct_eq_32(&actual_hash, expected_ciphertext_hash) {
        return Err("Verifikasi SHA-256 ciphertext_hash MKST v2 gagal".to_string());
    }

    Ok(total_written)
}
