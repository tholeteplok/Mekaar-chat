# Kebijakan Keamanan — Mekaar Chat

Mekaar Chat adalah proyek *open-source* yang berfokus pada perpesanan pribadi terenkripsi dan keselamatan personal (*Guardian* & *SOS*). Sebagaimana dinyatakan di `README.md`, proyek ini belum menjalani audit kriptografi komersial pihak ketiga, sehingga laporan kerentanan yang bertanggung jawab dari komunitas sangat dihargai.

## Ruang Lingkup Keamanan

Kami menerima laporan kerentanan untuk seluruh komponen di repositori ini:
* Aplikasi klien Flutter (`lib/`), termasuk E2EE 1:1/grup, penyimpanan lokal `sqflite_sqlcipher`, mekanisme **Dua PIN (Master/Guest)**, dan *Vault*.
* Modul native Rust (`rust/src/api/`: `memory_guard`, `stream_cipher`, `shredder`, `safety_signature`).
* Skema PostgreSQL, kebijakan RLS, dan Edge Functions di `supabase/`.
* Portal web admin (`admin_portal/`), termasuk autentikasi, RBAC, dan penampil bukti.

## Cara Melaporkan Kerentanan

**Jangan membuka GitHub Issue publik untuk celah keamanan.**

Laporkan temuan secara privat melalui **GitHub Security Advisories**:
1. Buka tab **Security** pada repositori `tholeteplok/Mekaar-chat`.
2. Pilih **Advisories** → **Report a vulnerability**.
3. Sertakan deskripsi celah, berkas/baris kode terdampak, langkah reproduksi (*Proof of Concept*), dan estimasi dampaknya.

## Prinsip Penanganan

* Kami berupaya memberikan tanggapan awal secepat mungkin dan berkoordinasi sebelum rincian kerentanan dipublikasikan.
* Hindari melakukan pengujian pada *instance* Supabase milik pihak lain tanpa izin; gunakan lingkungan *self-hosted* lokal untuk reproduksi.
