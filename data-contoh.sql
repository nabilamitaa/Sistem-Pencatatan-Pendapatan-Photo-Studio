-- =====================================================================
-- DATA CONTOH KILAS STUDIO (untuk demo / presentasi)
-- =====================================================================
-- Mengisi sekitar 60 hari terakhir dan 3 minggu ke depan dengan sesi sewa ruang,
-- memakai PELANGGAN YANG SUDAH ADA di tabel customers.
--
-- Semua data dibuat lewat alur yang sama seperti aplikasi (trigger & fungsi database):
-- harga dihitung dari tarif ruang, jadwal tidak bentrok, jurnal terbentuk otomatis,
-- sehingga Buku Besar, Neraca Saldo, dan Laporan ikut terisi dan tetap seimbang.
--
-- Skenario yang dibuat:
--   * sesi selesai & lunas (DP saat booking, pelunasan di hari sesi)
--   * sesi selesai dengan sisa tagihan (piutang) atau belum dibayar sama sekali
--   * sesi dibatalkan dengan refund, dan dibatalkan dengan DP hangus
--   * sesi terjadwal ke depan, sebagian sudah DP
--   * sebagian transaksi memakai promo resmi (diskon); metode bayar tunai, transfer, QRIS, kartu
--   * pencatat transaksi & pembayaran diambil acak dari pengguna aktif (owner/admin)
--   * dua pengajuan pembatalan dari admin yang menunggu persetujuan owner
--
-- Setiap transaksi contoh diberi catatan "[Data contoh]".
-- Script menolak berjalan dua kali. Untuk mengosongkan lagi, jalankan
-- backend/reset-histori-transaksi.sql (menghapus SEMUA transaksi, bukan hanya contoh).
--
-- Jalankan di SQL Editor setelah schema.sql dan migration 202612060004.
-- Hasilnya acak tetapi selalu sama setiap kali dijalankan pada database kosong (setseed).
-- =====================================================================

do $$
declare
  v_customers uuid[];
  v_packages uuid[];
  v_event_types text[] := array['Foto keluarga', 'Wisuda', 'Prewedding', 'Ulang tahun', 'Foto produk',
                                'Maternity', 'Foto grup kantor', 'Pas foto keluarga', 'Foto komunitas', 'Lamaran'];
  v_methods text[] := array['cash', 'cash', 'transfer', 'transfer', 'qris', 'qris', 'qris', 'card'];
  v_durations int[] := array[60, 60, 90, 120, 120, 180];
  v_rules uuid[];
  v_users text[];
  v_rule uuid;
  v_dur int;
  v_today date := public.today_wib();
  v_day date;
  v_booked date;
  v_start timestamptz;
  v_id uuid;
  v_trx public.photobooth_transactions%rowtype;
  v_dp numeric;
  v_scenario float;
  v_made int := 0;
  v_skipped int := 0;
  i int;
begin
  if exists (select 1 from public.photobooth_transactions where notes like '[Data contoh]%') then
    raise exception 'Data contoh sudah pernah diisi. Jalankan reset-histori-transaksi.sql dulu jika ingin mengisi ulang.';
  end if;

  select array_agg(id order by created_at, full_name) into v_customers from public.customers;
  if v_customers is null then
    raise exception 'Tabel customers masih kosong. Tambahkan pelanggan dulu di Master Data, lalu jalankan script ini lagi.';
  end if;

  -- Ruang Classic lebih sering dipakai daripada Noir (urutan tarif termurah lebih dulu).
  select array_agg(id order by price) into v_packages
  from public.photobooth_packages where active and room_id is not null;
  if coalesce(array_length(v_packages, 1), 0) = 0 then
    raise exception 'Belum ada ruang aktif. Jalankan schema.sql terlebih dahulu.';
  end if;
  v_packages := v_packages || v_packages[1] || v_packages[1] || v_packages[least(2, array_length(v_packages, 1))];

  select array_agg(id order by code) into v_rules
  from public.discount_rules where active and min_duration_minutes = 0;
  select array_agg(email order by role desc, created_at) into v_users from public.app_users where active;

  perform setseed(0.2026);

  -- ------------------------------------------------------------ sesi yang sudah lewat
  for i in 1..40 loop
    v_day := v_today - (2 + floor(random() * 58))::int;
    v_booked := greatest(v_day - floor(random() * 8)::int, v_today - 75);
    v_start := (v_day + make_time(9 + floor(random() * 9)::int, case when random() < .5 then 0 else 30 end, 0))
               at time zone 'Asia/Jakarta';
    v_dur := v_durations[1 + floor(random() * array_length(v_durations, 1))::int];
    v_rule := case when random() < .25 and v_rules is not null then v_rules[1 + floor(random() * array_length(v_rules, 1))::int] end;
    begin
      insert into public.photobooth_transactions
        (customer_id, package_id, event_type, duration_minutes, package_price, discount, total_amount,
         transaction_date, event_start, notes, discount_rule_id, recorded_by)
      values (v_customers[1 + floor(random() * array_length(v_customers, 1))::int],
              v_packages[1 + floor(random() * array_length(v_packages, 1))::int],
              v_event_types[1 + floor(random() * array_length(v_event_types, 1))::int],
              v_dur, 0, null, 0, v_booked, v_start, '[Data contoh]',
              v_rule, v_users[1 + floor(random() * coalesce(array_length(v_users, 1), 1))::int])
      returning * into v_trx;
    exception when exclusion_violation then
      v_skipped := v_skipped + 1;  -- jadwal bentrok dengan sesi contoh lain: lewati
      continue;
    end;

    v_scenario := random();
    v_dp := least(v_trx.total_amount, round(v_trx.total_amount * 0.5 / 1000) * 1000);

    if v_scenario < 0.62 then
      -- Selesai & lunas: DP saat booking, pelunasan di hari sesi.
      insert into public.photobooth_payments (transaction_id, payment_date, amount, method, notes, recorded_by)
      values (v_trx.id, v_booked, v_dp, v_methods[1 + floor(random() * 8)::int], 'DP', v_trx.recorded_by);
      update public.photobooth_transactions set service_status = 'Selesai' where id = v_trx.id;
      if v_trx.total_amount - v_dp > 0 then
        insert into public.photobooth_payments (transaction_id, payment_date, amount, method, notes, recorded_by)
        values (v_trx.id, v_day, v_trx.total_amount - v_dp, v_methods[1 + floor(random() * 8)::int], 'Pelunasan', v_trx.recorded_by);
      end if;
    elsif v_scenario < 0.76 then
      -- Selesai, baru DP: sisa menjadi piutang.
      insert into public.photobooth_payments (transaction_id, payment_date, amount, method, notes, recorded_by)
      values (v_trx.id, v_booked, v_dp, v_methods[1 + floor(random() * 8)::int], 'DP', v_trx.recorded_by);
      update public.photobooth_transactions set service_status = 'Selesai' where id = v_trx.id;
    elsif v_scenario < 0.84 then
      -- Selesai, belum dibayar sama sekali (mis. klien korporat bayar belakangan).
      update public.photobooth_transactions set service_status = 'Selesai' where id = v_trx.id;
    elsif v_scenario < 0.93 then
      -- Dibatalkan, DP dikembalikan.
      insert into public.photobooth_payments (transaction_id, payment_date, amount, method, notes, recorded_by)
      values (v_trx.id, v_booked, v_dp, v_methods[1 + floor(random() * 8)::int], 'DP', v_trx.recorded_by);
      perform public.photobooth_cancel_transaction(v_trx.id, 'Klien membatalkan sesi', 'refund');
    else
      -- Dibatalkan mendadak, DP hangus sesuai kebijakan studio.
      insert into public.photobooth_payments (transaction_id, payment_date, amount, method, notes, recorded_by)
      values (v_trx.id, v_booked, v_dp, v_methods[1 + floor(random() * 8)::int], 'DP', v_trx.recorded_by);
      perform public.photobooth_cancel_transaction(v_trx.id, 'Batal kurang dari H-2 sebelum sesi', 'forfeit');
    end if;
    v_made := v_made + 1;
  end loop;

  -- ------------------------------------------------------------ sesi terjadwal ke depan
  for i in 1..12 loop
    v_day := v_today + (1 + floor(random() * 21))::int;
    v_booked := v_today - floor(random() * 5)::int;
    v_start := (v_day + make_time(9 + floor(random() * 9)::int, case when random() < .5 then 0 else 30 end, 0))
               at time zone 'Asia/Jakarta';
    v_dur := v_durations[1 + floor(random() * array_length(v_durations, 1))::int];
    v_rule := case when random() < .25 and v_rules is not null then v_rules[1 + floor(random() * array_length(v_rules, 1))::int] end;
    begin
      insert into public.photobooth_transactions
        (customer_id, package_id, event_type, duration_minutes, package_price, discount, total_amount,
         transaction_date, event_start, notes, discount_rule_id, recorded_by)
      values (v_customers[1 + floor(random() * array_length(v_customers, 1))::int],
              v_packages[1 + floor(random() * array_length(v_packages, 1))::int],
              v_event_types[1 + floor(random() * array_length(v_event_types, 1))::int],
              v_dur, 0, null, 0, v_booked, v_start, '[Data contoh]',
              v_rule, v_users[1 + floor(random() * coalesce(array_length(v_users, 1), 1))::int])
      returning * into v_trx;
    exception when exclusion_violation then
      v_skipped := v_skipped + 1;
      continue;
    end;
    if random() < 0.6 then
      v_dp := least(v_trx.total_amount, round(v_trx.total_amount * 0.5 / 1000) * 1000);
      insert into public.photobooth_payments (transaction_id, payment_date, amount, method, notes, recorded_by)
      values (v_trx.id, v_booked, v_dp, v_methods[1 + floor(random() * 8)::int], 'DP', v_trx.recorded_by);
    end if;
    v_made := v_made + 1;
  end loop;

  -- Dua pengajuan pembatalan dari admin yang menunggu keputusan owner (menu Persetujuan).
  insert into public.approval_requests (transaction_id, kind, settlement, reason, requested_by)
  select t.id, 'cancel', case when n = 1 then 'refund' else 'forfeit' end,
         case when n = 1 then 'Pelanggan pindah jadwal ke luar kota, minta DP dikembalikan'
              else 'Pelanggan membatalkan H-1, sesuai kebijakan DP hangus' end,
         coalesce((select email from public.app_users where active and role = 'admin' order by created_at limit 1), t.recorded_by)
  from (select id, recorded_by, row_number() over (order by event_start) as n
        from public.photobooth_transactions
        where notes like '[Data contoh]%' and service_status = 'Menunggu Pelaksanaan' and paid_amount > 0) t
  where n <= 2;

  raise notice 'Data contoh dibuat: % transaksi (% dilewati karena jadwal bentrok).', v_made, v_skipped;
end $$;

-- Ringkasan hasil
select 'Transaksi' as data, count(*)::text as jumlah from public.photobooth_transactions where notes like '[Data contoh]%'
union all select '  sesi selesai', count(*)::text from public.photobooth_transactions where notes like '[Data contoh]%' and service_status = 'Selesai'
union all select '  terjadwal', count(*)::text from public.photobooth_transactions where notes like '[Data contoh]%' and service_status = 'Menunggu Pelaksanaan'
union all select '  dibatalkan', count(*)::text from public.photobooth_transactions where notes like '[Data contoh]%' and service_status = 'Dibatalkan'
union all select 'Pembayaran', count(*)::text from public.photobooth_payments p join public.photobooth_transactions t on t.id = p.transaction_id where t.notes like '[Data contoh]%'
union all select 'Pengajuan menunggu', count(*)::text from public.approval_requests where status = 'pending'
union all select 'Jurnal', count(*)::text from public.photobooth_journals
union all select 'Pendapatan diakui (Rp)', to_char(sum(revenue_recognized), 'FM999G999G999G999') from public.photobooth_transactions
union all select 'Piutang usaha / akun 1101 (Rp)', to_char(coalesce(sum(receivable_amount), 0), 'FM999G999G999G999') from public.photobooth_transactions where service_status = 'Selesai'
union all select 'Tagihan sesi terjadwal (Rp)', to_char(coalesce(sum(receivable_amount), 0), 'FM999G999G999G999') from public.photobooth_transactions where service_status = 'Menunggu Pelaksanaan'
union all select 'Neraca saldo', case when sum(debit) = sum(credit) then 'Seimbang' else 'TIDAK seimbang' end from public.photobooth_journal_lines;
