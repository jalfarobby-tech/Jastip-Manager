# Jastip Manager

Aplikasi pencatat jastip: barang, pesanan (termasuk impor chat WhatsApp), daftar belanja, tagihan, dan untung.
Dua halaman, tanpa proses build: `index.html` (halaman depan sebelum login) dan `app.html` (aplikasinya). Data disimpan di Supabase, login dengan email.

## Peran
- **Pemilik**: melihat semua, termasuk kurs, modal, dan untung. Mengelola anggota.
- **Pencatat**: mencatat barang, pesanan, pembayaran. Tidak bisa melihat kurs, modal, atau untung.
- **Petugas belanja**: yang membeli barang di toko. Hanya melihat daftar belanja dan menandai barang yang sudah dibeli (di database perannya bernama `pembeli`).

## Pasang (sekali saja)

### 1. Database
Di Supabase buka **SQL Editor > New query**. Kalau `schema.sql` lama sudah pernah dijalankan, cukup jalankan
`database/tambahan-import-log.sql` lalu `database/tambahan-pengiriman.sql` (status pengiriman dan info pembayaran), lalu `database/tambahan-optimasi.sql` dan `database/tambahan-optimasi-2.sql` (indeks, RLS ringan, Realtime). Kalau belum, jalankan `database/schema-lengkap.sql` (sudah termasuk tambahan itu).

### 2. GitHub Pages
1. Buat repo baru (public), misalnya `jastip`.
2. Upload `index.html`, `app.html`, `manifest.webmanifest`, `icon.svg`, `icon-192.png`, `icon-512.png` ke root repo.
3. **Settings > Pages > Build and deployment > Source: Deploy from a branch**, pilih `main` dan `/ (root)`, lalu Save.
4. Tunggu sekitar satu menit. Alamatnya `https://USERNAME.github.io/jastip/`.

### 3. Supabase
- **Authentication > URL Configuration**: isi **Site URL** dengan alamat GitHub Pages tadi.
- **Authentication > Providers > Email**: matikan **Confirm email** supaya karyawan bisa langsung masuk setelah daftar
  (kalau dibiarkan menyala, setiap akun baru harus klik tautan di emailnya dulu).

## Pemakaian pertama
1. Buka alamat aplikasi, **Daftar** dengan email pemilik, lalu **Buat toko**.
2. Buat trip (kurs, fee, pembulatan), tambah barang, lalu impor chat grup WhatsApp.
3. Karyawan daftar sendiri di alamat yang sama. Pemilik buka **Pengaturan > Anggota**, masukkan email karyawan, pilih perannya.

## Catatan
- Kunci di dalam `app.html` adalah anon key yang memang publik. Jangan pernah memasukkan `service_role`/secret key atau password database ke repo.
- Supabase gratis menjeda proyek yang tidak dipakai satu minggu. Buka aplikasi sesekali, atau aktifkan lagi lewat dashboard.
- Paket gratis tidak punya cadangan otomatis. Ekspor data berkala dari dashboard Supabase.
- Pencatat memasukkan harga toko dan bisa menaksir modal kalau tahu kurs pasar. Kalau ingin lebih ketat, jadikan input harga khusus pemilik.

## Hemat kuota Supabase
- Aplikasi hanya mengunduh data trip yang sedang dibuka. Barang, pesanan, dan pembayaran trip lama tidak ikut terunduh.
- Perubahan dari HP lain datang lewat Realtime, dan hanya tabel yang berubah yang dimuat ulang. Pemeriksaan berkala hanya cadangan (tiap 3 menit saat Realtime tersambung).
- Proyek Supabase gratis dijeda kalau 7 hari tidak ada aktivitas. `.github/workflows/keepalive.yml` memanggil database ringan tiap 6 hari supaya tidak dijeda (1 permintaan kecil, bisa dijalankan manual lewat tab Actions).

## Pesan mandiri + bayar QRIS (tanpa payment gateway)
Pembeli memesan sendiri lewat `order.html?t=KODE`, membayar penuh lewat QRIS tokomu, lalu mengunggah bukti bayar. Kamu cek mutasi, tekan **Lunas**, dan pesanan otomatis masuk daftar belanja.

**Pasang sekali:**
1. Supabase > SQL Editor: jalankan `database/tambahan-pesan-mandiri.sql` (atau `database/jalankan-semua.sql`). Ini membuat tabel `orders`, `order_items`, `item_publik`, dua bucket penyimpanan (`publik` untuk foto barang dan QRIS, `bukti-bayar` yang privat), aturan keamanan (RLS), dan fungsi-fungsinya. Aman diulang.
2. Upload `order.html` ke GitHub Pages bersama file lainnya.
3. Di aplikasi: **Menu > Pesan mandiri**. Unggah gambar QRIS, isi foto dan kategori barang, lalu tekan **Buka pemesanan**. Salin atau bagikan tautannya ke WhatsApp.

**Alur harian:** pembeli pesan dan bayar, kamu dapat lencana di tab **Bayar**, buka pesanannya, cocokkan nominal dengan mutasi rekening, lalu **Verifikasi lunas** atau **Tolak** (pembeli melihat alasannya dan bisa kirim bukti baru).

**Keamanan dan hemat kuota:**
- Pengunjung tidak punya akses langsung ke tabel apa pun. Katalog, pesanan, dan unggah bukti lewat fungsi kecil di database. Harga selalu dihitung server, jadi tidak bisa diubah dari browser. Harga beli, kurs, untung, dan pesanan orang lain tidak pernah terbaca pengunjung.
- Bukti bayar disimpan di bucket privat. Hanya pemilik dan pencatat toko itu yang bisa melihatnya (tautan sementara 5 menit).
- Foto barang dan bukti bayar dikecilkan di HP sebelum diunggah (WebP, lebar maksimal 800 px, kualitas 0,75). Foto barang juga dibuatkan thumbnail 360 px untuk katalog supaya hemat kuota.
- Stok yang diisi di aplikasi ikut menjaga barang tidak terjual dua kali. Pesanan yang belum dibayar menahan stok 48 jam.
- Satu nomor WhatsApp maksimal 3 pesanan yang belum dibayar. Antrean satu trip maksimal 400.
- Menu **Pesan mandiri > Hapus bukti bayar lama** membersihkan foto bukti bayar lama supaya penyimpanan gratis tidak penuh.
- Ongkir tidak masuk tagihan di halaman pesan. Kabari ongkirnya lewat WhatsApp dan catat di tab Kirim.
