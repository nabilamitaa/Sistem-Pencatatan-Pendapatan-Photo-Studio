-- =====================================================================
-- RESET HISTORI TRANSAKSI KILAS STUDIO
-- =====================================================================
-- PERHATIAN: script ini MENGHAPUS PERMANEN dan tidak dapat dibatalkan:
--   * semua transaksi photobooth, add-on transaksi, dan pembayarannya
--   * semua jurnal umum beserta barisnya (buku besar & neraca saldo jadi kosong)
--   * semua reservasi studio lama dan tagihannya (tabel reservations & payments)
--   * semua pengajuan pembatalan/koreksi
-- Nomor TRX-/PAY-/JRN- dimulai lagi dari 00001.
--
-- TIDAK dihapus: pelanggan, ruang studio, paket, promo, daftar akun, metode pembayaran,
-- periode akuntansi, pengaturan, pengguna (owner/admin), dan user login.
--
-- Sebelum menjalankan, sebaiknya unduh cadangan: Supabase Dashboard > Database > Backups,
-- atau export tabel lewat Table Editor.
-- Jalankan di SQL Editor setelah schema.sql dan migration 202612060004.
-- =====================================================================

begin;

-- TRUNCATE tidak menjalankan trigger per baris, sehingga proteksi "jurnal posted
-- tidak dapat dihapus" tidak menghalangi reset yang disengaja ini.
truncate table
    public.approval_requests,
    public.photobooth_journal_lines,
    public.photobooth_journals,
    public.photobooth_payments,
    public.photobooth_transaction_addons,
    public.photobooth_transactions,
    public.payments,
    public.reservations;

alter sequence public.photobooth_transaction_sequence restart with 1;
alter sequence public.photobooth_payment_sequence restart with 1;
alter sequence public.photobooth_journal_sequence restart with 1;

-- Paket lama (REG/PREM) sudah tidak terpakai setelah transaksi kosong.
delete from public.photobooth_packages where code in ('REG', 'PREM');

-- Ringkasan hasil: semua jumlah harus 0, kecuali paket aktif = 3.
select 'photobooth_transactions' as tabel, count(*) as jumlah from public.photobooth_transactions
union all select 'photobooth_payments', count(*) from public.photobooth_payments
union all select 'photobooth_journals', count(*) from public.photobooth_journals
union all select 'reservations', count(*) from public.reservations
union all select 'paket aktif', count(*) from public.photobooth_packages where active;

commit;
