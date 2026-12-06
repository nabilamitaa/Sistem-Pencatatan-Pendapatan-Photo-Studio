# Kilas Studio — Sistem Pencatatan Pendapatan Foto Studio

Aplikasi web untuk mencatat sewa ruang foto studio dari jadwal sesi, tagihan, dan pembayaran sampai jurnal akuntansi, buku besar, neraca saldo, dan laporan pendapatan. Frontend dibuat dengan HTML, CSS, dan JavaScript tanpa framework; data, autentikasi, dan aturan bisnis ada di Supabase (PostgreSQL).

## Dua peran pengguna

Sistem menerapkan **pemisahan tugas** (*segregation of duties*): staf yang mencatat transaksi dan menerima uang tidak dapat menetapkan harga, memberi diskon sendiri, membatalkan transaksi, atau melihat laporan keuangan. Semua batasan ditegakkan **di database** (RLS dan trigger), bukan hanya dengan menyembunyikan menu.

| Fitur | Owner (pemilik, 1 orang) | Admin (staf) |
|---|---|---|
| Buat transaksi / booking, catat pembayaran | ✓ | ✓ |
| Tandai sesi selesai | ✓ | ✓ |
| Tambah pelanggan | ✓ | ✓ |
| Diskon | Promo resmi atau diskon manual | **Hanya memilih promo resmi**, potongan dihitung sistem |
| Batalkan transaksi (refund / DP hangus) | Langsung | **Mengajukan**, diproses setelah owner menyetujui |
| Koreksi data yang salah input | Langsung (pembatalan / jurnal pembalik) | **Mengajukan koreksi** ke owner |
| Jurnal | Semua jurnal, Buku Besar, Neraca Saldo | Hanya jurnal milik transaksi yang dibuka (di Detail transaksi) |
| Laporan pendapatan | ✓ | ✗ |
| Tarif ruang, promo, pengaturan pajak | Mengubah | Melihat |
| Kelola pengguna | ✓ | ✗ |

Tampilan setiap peran juga berbeda:

- **Dashboard owner** berisi posisi keuangan, tren pendapatan 6 bulan, pengajuan yang menunggu persetujuan, status pembayaran, dan pendapatan per ruang.
- **Dashboard admin** berisi pekerjaan hari ini: kas yang ia terima hari ini, jadwal setiap ruang, sesi yang perlu ditandai selesai, piutang yang perlu ditagih, rekap kas per metode untuk dicocokkan saat tutup shift, dan status pengajuannya.
- **Jejak audit**: setiap transaksi, pembayaran, dan pengajuan mencatat siapa yang menginput (diambil dari sesi login, tidak bisa dipalsukan), serta siapa yang memutuskan dan kapan.

## Fitur

- Login melalui Supabase Auth. Hanya email yang terdaftar dan aktif di tabel `app_users` yang dapat masuk.
- **Transaksi Pendapatan**: sesi sewa ruang dengan tanggal, jam mulai, durasi, dan promo. Klik nomor transaksi untuk membuka **detail** (rincian tagihan, pembayaran, pengajuan, dan *jurnal yang terbentuk*).
- **Pembayaran**: DP, cicilan, pelunasan, dan refund per metode (tunai, transfer, QRIS, kartu), dengan nama pencatatnya.
- **Piutang**: piutang usaha (sesi selesai belum lunas, sama dengan akun 1101) beserta umurnya, dipisahkan dari tagihan sesi terjadwal yang belum menjadi piutang.
- **Master Data**: pelanggan, ruang dan tarif, promo, layanan tambahan, daftar akun, pengaturan pajak, serta profil usaha untuk invoice (sebagian hanya untuk owner).
- **Akuntansi (owner)**: Jurnal Umum, Buku Besar, Neraca Saldo.
- **Pengawasan (owner)**: Laporan pendapatan, Persetujuan pengajuan admin, dan Pengguna.

## Invoice dan kuitansi

Setiap pencatatan punya **dokumen sumber**:

| Dokumen | Nomor | Kapan | Isi utama |
|---|---|---|---|
| **Invoice** | `INV-…` (berpasangan dengan `TRX-…`) | Terbuka otomatis setelah booking dibuat; dapat dibuka lagi dari Detail transaksi atau tombol *Tagih* di menu Piutang | Data studio & pelanggan, ruang dan jadwal, sewa (jam × tarif), promo, PPN (jika PKP), total, pembayaran yang sudah masuk, sisa tagihan, DP minimal, cara bayar, ketentuan; status *Belum dibayar / DP diterima / Jatuh tempo / Lunas / Dibatalkan* |
| **Kuitansi** | `PAY-…` | Terbuka otomatis setelah pembayaran dicatat; dapat dibuka lagi dari menu Pembayaran atau Detail transaksi | Telah terima dari, jumlah dan **terbilang**, untuk pembayaran (DP / sebagian / pelunasan), metode, sisa tagihan setelah pembayaran ini, nama penerima |

- Tombol **Cetak / simpan PDF** mencetak satu halaman A4 (pilih *Simpan sebagai PDF* di dialog cetak browser).
- Tombol **Kirim via WhatsApp** membuka WhatsApp ke nomor pelanggan dengan pesan tagihan atau tanda terima yang sudah terisi. Nomor `08…` otomatis diubah ke format `628…`.
- Isi dokumen diambil langsung dari data yang dikunci database, sehingga tidak dapat diubah terpisah dari pembukuan. Setiap dokumen mencantumkan pencatat transaksi serta siapa dan kapan dokumen dicetak.
- Jika usaha PKP, invoice memuat keterangan *bukan Faktur Pajak*. Faktur Pajak resmi dibuat melalui sistem DJP.
- Identitas studio, rekening, DP minimal, ketentuan pembayaran, dan kebijakan pembatalan diatur owner di **Master Data > Profil & invoice**. **Nilai awalnya adalah contoh fiktif** (Bank Contoh, nomor rekening 000-000-0000); ganti sebelum invoice dikirim ke pelanggan.

## Aturan bisnis yang dijaga database

Aturan berikut dijalankan oleh trigger dan constraint di PostgreSQL, sehingga tetap berlaku walaupun data diubah lewat Table Editor atau API langsung, bukan hanya lewat aplikasi.

| Aturan | Penjelasan |
|---|---|
| Harga dihitung server | `harga sewa = tarif ruang per jam × durasi / 60`. Nilai harga yang dikirim browser diabaikan. |
| Tarif satu sumber | Tarif ruang disimpan di `studio_rooms.hourly_rate`; mengubahnya otomatis memperbarui paket ruang. |
| Jadwal tidak bentrok | Satu ruang tidak bisa dipesan dua sesi aktif yang jamnya beririsan (*exclusion constraint*). Slot dari transaksi yang dibatalkan bisa dipakai lagi. |
| Durasi sesi | 30–720 menit, kelipatan 30. |
| Pajak dapat diatur | `app_settings.tax_rate`: PKP = 0,11 (PPN 12% × DPP 11/12, PMK 131/2024); bukan PKP = 0. |
| Pendapatan diakui saat jasa selesai | Transaksi baru bisa ditandai *Selesai* setelah jam sesi berakhir. Status *Selesai* tidak bisa dikembalikan. |
| Promo | Diskon admin hanya dari promo aktif yang berlaku pada tanggal transaksi dan memenuhi minimal durasi; potongan dihitung database. |
| Hak admin | Admin hanya dapat mengubah status sesi menjadi *Selesai*; perubahan harga, jadwal, diskon, atau pembatalan ditolak database. |
| Pengajuan | Satu pengajuan menunggu per transaksi per jenis; hanya owner yang dapat memutuskan; penolakan wajib diberi alasan. |
| Owner | Tepat satu owner; owner tidak dapat menonaktifkan atau mengubah peran akunnya sendiri. |
| Pembayaran | Tidak boleh melebihi sisa tagihan, tidak boleh bertanggal masa depan, dan tidak boleh sebelum tanggal transaksi. Pembayaran yang sudah dijurnal tidak bisa diubah atau dihapus. |
| Pembatalan | Hanya owner (langsung atau lewat persetujuan pengajuan), hanya untuk sesi yang belum selesai, wajib diberi alasan. Uang yang sudah dibayar dikembalikan (refund) atau dinyatakan hangus. |
| Jurnal | Harus seimbang, tidak bisa diubah atau dihapus setelah diposting (koreksi lewat `reverse_journal`), dan ditolak bila periodenya *closed*. Periode bulanan dibuat otomatis. |
| Zona waktu | Semua tanggal bisnis memakai WIB (`today_wib()`), bukan UTC server. |

## Alur akuntansi

| Kejadian | Jurnal otomatis |
|---|---|
| Pembayaran sebelum sesi selesai | Dr Kas/Bank/QRIS (neto), Dr 5201 Beban MDR (jika ada fee) — Cr 2101 Pendapatan Diterima di Muka |
| Sesi ditandai selesai | Dr 2101 (yang sudah dibayar), Dr 1101 Piutang (sisa), Dr 4201 Diskon — Cr 4001 Pendapatan Sewa Studio (harga bruto), Cr 2102 Utang Pajak (jika PKP) |
| Pembayaran setelah sesi selesai | Dr Kas/Bank/QRIS — Cr 1101 Piutang Usaha |
| Batal + refund | Dr 2101 — Cr Kas/Bank/QRIS (per pembayaran) |
| Batal + dana hangus | Dr 2101 — Cr 4901 Pendapatan Lain-lain Pembatalan |

Catatan akun:

- **4201 Diskon Penjualan** adalah akun *kontra pendapatan* (jenis pendapatan, saldo normal debit), bukan beban.
- **Metode pembayaran**: Tunai → 1001 Kas, Transfer/Kartu → 1002 Bank, QRIS → 1003 QRIS Clearing.
- **Fee MDR** per metode diatur di kolom `payment_methods.fee_percent`. Nilai awalnya 0; isi sesuai tarif dari penyedia pembayaran Anda.

## Pajak

Sejak 1 Januari 2025, PPN dihitung 12% × DPP nilai lain 11/12, sehingga tarif efektifnya 11% untuk jasa non-mewah (PMK 131/2024). PPN hanya dipungut oleh Pengusaha Kena Pajak (PKP). Usaha dengan omzet sampai Rp4,8 miliar per tahun dapat tidak dikukuhkan sebagai PKP; pajaknya berupa PPh Final UMKM 0,5% dari omzet, yang ditanggung usaha dan tidak ditagihkan ke pelanggan.

Pilih status pajak di **Master Data > Pengaturan pajak**. Perubahan hanya berlaku untuk transaksi baru. Ketentuan pajak bisa berubah; pastikan dengan konsultan pajak atau KPP.

## Struktur Folder

```text
backend/
  app.js                        # Server Node.js opsional; hanya menyajikan folder frontend/
  schema.sql                    # Langkah 1: tabel, admin, pengaturan, seed akun/ruang, RLS
  data-contoh.sql               # Opsional: isi data demo memakai pelanggan yang sudah ada
  reset-histori-transaksi.sql   # Opsional: hapus permanen semua histori transaksi & jurnal

supabase/
  migrations/202612060004_repair_accounting_sql.sql  # Langkah 2: pajak, jadwal, jurnal, pembatalan
  tests/202612060004_repair_accounting_sql_test.sql  # Test otomatis (semua perubahan di-rollback)

frontend/
  index.html        # Halaman login dan aplikasi
  revenue-app.js    # Logika antarmuka dan koneksi langsung ke Supabase
  app-final.css     # Tampilan responsif
  assets/logo.svg   # Logo (juga favicon)
```

Nama tabel transaksi berawalan `photobooth_` karena berasal dari versi awal. Isinya kini adalah transaksi sewa ruang foto studio; nama tabel tidak diubah agar data lama tetap kompatibel.

## Menyiapkan Supabase

1. Buat akun login owner di **Authentication > Users** dan pastikan emailnya terkonfirmasi.
2. Buka **SQL Editor**, jalankan seluruh isi `backend/schema.sql`.
3. Jalankan seluruh isi `supabase/migrations/202612060004_repair_accounting_sql.sql`.
4. Daftarkan owner (sekali saja, huruf kecil):
   ```sql
   insert into public.app_users (email, full_name, role)
   values ('email-owner@domain.com', 'Nama Owner', 'owner');
   ```
   Jika sebelumnya memakai versi dengan tabel `app_admins`, langkah ini otomatis: email yang terdaftar paling awal menjadi owner, sisanya menjadi admin, dan tabel lama dihapus.
5. Jalankan `supabase/tests/202612060004_repair_accounting_sql_test.sql`. Hasilnya harus `Semua test lulus`. Test tidak meninggalkan data karena diakhiri `rollback`.
6. Matikan pendaftaran publik (**Authentication > Sign In / Providers**).
7. Masuk sebagai owner, lalu pilih status pajak di **Master Data > Pengaturan pajak**.

**Menambah admin:** buat akun login staf di **Authentication > Users** (*Add user* atau *Invite*). Setelah itu owner menambahkan email dan nama staf tersebut di menu **Pengguna** aplikasi. Admin yang keluar dari pekerjaan cukup dinonaktifkan; riwayat transaksinya tetap tersimpan.

Kedua file SQL aman dijalankan ulang, dalam urutan apa pun setelah pemasangan pertama. Setiap kali dijalankan, semua policy dipasang ulang dalam mode khusus admin.

### Ruang studio

| Ruang | Tarif per jam | Kapasitas |
|---|---|---|
| Ruang Classic (`ROOM-01`) | Rp 300.000 | 5 orang |
| Ruang Bloom (`ROOM-02`) | Rp 500.000 | 10 orang |
| Ruang Noir (`ROOM-03`) | Rp 1.200.000 | 30 orang |

Menjalankan ulang `schema.sql` mengembalikan nama, tarif, dan kapasitas ketiga ruang ke nilai di atas.

### Mengisi data contoh untuk demo

`backend/data-contoh.sql` mengisi sekitar 50 sesi selama 60 hari terakhir dan 3 minggu ke depan, **memakai pelanggan yang sudah ada** (minimal satu pelanggan). Isinya mencakup sesi selesai dan lunas, sesi dengan piutang, sesi belum dibayar, pembatalan dengan refund maupun dana hangus, sesi terjadwal dengan atau tanpa DP, diskon, dan berbagai metode pembayaran. Data dibuat lewat trigger yang sama dengan aplikasi, sehingga jurnal, buku besar, neraca saldo, dan laporan ikut terisi dan tetap seimbang. Pencatatnya dipilih acak dari pengguna aktif, sebagian memakai promo, dan ada dua pengajuan pembatalan yang menunggu owner. Setiap transaksi contoh bercatatan `[Data contoh]`. Script menolak dijalankan dua kali; untuk mengosongkan, gunakan script reset di bawah.

### Mengosongkan histori transaksi

`backend/reset-histori-transaksi.sql` menghapus **permanen** semua transaksi, pembayaran, jurnal, dan reservasi lama, lalu mengulang penomoran dari 00001. Pelanggan, ruang, promo, akun, pengaturan, pengguna (owner/admin), dan user login tetap ada. Unduh cadangan lebih dulu di **Database > Backups**.

## Menjalankan Aplikasi

**Tanpa Node.js:** buka folder project di VS Code, pasang extension **Live Server**, klik kanan `frontend/index.html`, lalu pilih **Open with Live Server**.

**Dengan Node.js 18+ (opsional):** jalankan `node backend/app.js`, lalu buka `http://localhost:3000`. Server ini hanya menyajikan file statis dan endpoint `GET /api/health`.

URL project dan publishable key ada di bagian atas `frontend/revenue-app.js`. Publishable key memang boleh terlihat di browser; keamanan data ditegakkan oleh Row Level Security dan tabel `app_users`. Jangan pernah menaruh `service_role` key atau secret key di frontend maupun repository GitHub.

## Mengunggah ke GitHub melalui Browser

Unggah `README.md`, `.gitignore`, serta folder `backend`, `frontend` (termasuk `assets/`), dan `supabase`. Jangan unggah file `.env`, password, access token, atau `service_role` key.

## Batasan Saat Ini

- Transaksi belum bisa diedit dari aplikasi. Bila salah input, batalkan lalu buat ulang. Perubahan jadwal untuk sesi yang belum berlangsung bisa dilakukan lewat Table Editor dan tetap divalidasi database.
- Transaksi yang sudah *Selesai* tidak dapat dibatalkan dari aplikasi; koreksinya memakai `reverse_journal` di SQL Editor.
- Layanan tambahan (add-on) baru tampil di Master Data; belum bisa dipilih di transaksi.
- Saldo 1003 QRIS Clearing belum dipindahkan otomatis ke Bank saat dana QRIS cair (settlement); catat dengan jurnal manual `post_journal`.
- PPN atas uang muka diakui sebagai Utang Pajak saat sesi selesai (penyederhanaan). Secara ketentuan, PPN terutang sejak uang muka diterima.
- Nomor TRX/PAY/JRN berurutan terus dan tidak diulang dari 00001 setiap tahun.
- Pengajuan koreksi bersifat catatan untuk owner; tindak lanjutnya (pembatalan atau `reverse_journal`) dilakukan owner secara manual, lalu pengajuan ditandai selesai.
- Admin dapat melihat semua transaksi dan pembayaran karena dibutuhkan untuk menagih; yang dibatasi adalah wewenang (harga, diskon, pembatalan) dan laporan akuntansi.
- Tabel reservasi lama (`reservations`, `payments`) hanya dipertahankan untuk arsip dan tidak dipakai antarmuka.
