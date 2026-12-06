-- Test otomatis Kilas Studio. Semua perubahan di-rollback di akhir (tidak meninggalkan data).
-- Aman dijalankan pada database yang sudah berisi transaksi (data test diberi awalan "TEST").
-- Jalankan di SQL Editor setelah schema.sql dan migration 202612060004.
-- Jika ada yang gagal, script berhenti dengan pesan "TEST GAGAL: ...".
begin;

-- ======================= A. Mesin jurnal (sebagai pemilik database) =======================

-- A1. Jurnal tidak seimbang ditolak.
do $$ declare v_failed boolean := false; begin
  begin
    perform public.post_journal(
      jsonb_build_object('description','Test tidak seimbang','source_event','test_unbalanced'),
      jsonb_build_array(
        jsonb_build_object('account_code','1001','debit',100,'credit',0),
        jsonb_build_object('account_code','4001','debit',0,'credit',90)));
  exception when others then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: jurnal tidak seimbang diterima.'; end if;
end $$;

-- A2. Jurnal posted tidak dapat diedit/dihapus; reversal menetralkan saldo.
do $$ declare v_journal_id uuid; v_reversal_id uuid; v_update_failed boolean := false; v_delete_failed boolean := false;
              v_net numeric; begin
  v_journal_id := public.post_journal(
    jsonb_build_object('description','Test jurnal posted','source_event','test_posted'),
    jsonb_build_array(
      jsonb_build_object('account_code','1001','debit',1000,'credit',0),
      jsonb_build_object('account_code','4001','debit',0,'credit',1000)));
  begin update public.photobooth_journals set description = 'illegal' where id = v_journal_id;
  exception when others then v_update_failed := true; end;
  begin delete from public.photobooth_journals where id = v_journal_id;
  exception when others then v_delete_failed := true; end;
  if not v_update_failed or not v_delete_failed then raise exception 'TEST GAGAL: jurnal posted dapat dimutasi.'; end if;

  v_reversal_id := public.reverse_journal(v_journal_id, 'salah input');
  select sum(l.debit - l.credit) into v_net from public.photobooth_journal_lines l
  where l.journal_id in (v_journal_id, v_reversal_id);
  if v_net <> 0 then raise exception 'TEST GAGAL: reversal tidak menetralkan jurnal.'; end if;
end $$;

-- A3. Double posting event ditolak.
do $$ declare v_method_id uuid; v_reference_id uuid := '00000000-0000-0000-0000-000000000199'; v_failed boolean := false; begin
  select id into v_method_id from public.payment_methods where code = 'cash';
  perform public.post_dp_received('reservation', v_reference_id, 500000, v_method_id, 'DP test');
  begin perform public.post_dp_received('reservation', v_reference_id, 500000, v_method_id, 'DP duplicate');
  exception when others then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: double posting diterima.'; end if;
end $$;

-- A4. Periode tertutup ditolak; bulan tanpa periode dibuatkan periode otomatis.
do $$ declare v_period_id uuid; v_failed boolean := false; v_auto uuid; begin
  insert into public.accounting_periods (start_date, end_date, status)
  values ('2032-01-01', '2032-01-31', 'closed')
  on conflict (start_date, end_date) do update set status = 'closed';
  select id into v_period_id from public.accounting_periods where start_date = '2032-01-01'::date;
  begin
    perform public.post_journal(
      jsonb_build_object('journal_date','2032-01-15','description','Closed','source_event','test_closed'),
      jsonb_build_array(
        jsonb_build_object('account_code','1001','debit',100,'credit',0),
        jsonb_build_object('account_code','4001','debit',0,'credit',100)));
  exception when others then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: posting ke periode closed diterima.'; end if;

  perform public.post_journal(
    jsonb_build_object('journal_date','2033-03-10','description','Periode otomatis','source_event','test_auto_period'),
    jsonb_build_array(
      jsonb_build_object('account_code','1001','debit',100,'credit',0),
      jsonb_build_object('account_code','4001','debit',0,'credit',100)));
  select period_id into v_auto from public.photobooth_journals where source_event = 'test_auto_period';
  if v_auto is null then raise exception 'TEST GAGAL: jurnal tanpa periode tidak dibuatkan periode.'; end if;
end $$;

-- A5. Sesi studio selesai dengan diskon & pajak menghasilkan jurnal seimbang.
do $$ declare v_journal_id uuid; v_debit numeric; v_credit numeric; begin
  v_journal_id := public.post_session_completed('reservation', '00000000-0000-0000-0000-000000000299',
    p_total => 999000, p_deferred => 0, p_received => 0, p_tax => 99000, p_discount => 100000);
  select sum(debit), sum(credit) into v_debit, v_credit from public.photobooth_journal_lines where journal_id = v_journal_id;
  if v_debit <> v_credit then raise exception 'TEST GAGAL: jurnal sesi selesai tidak seimbang (% / %).', v_debit, v_credit; end if;
end $$;

-- A6. Diskon Penjualan adalah kontra-pendapatan bersaldo normal debit.
do $$ begin
  if not exists (select 1 from public.photobooth_accounts where code = '4201' and type = 'revenue'
                 and normal_balance = 'debit' and is_contra) then
    raise exception 'TEST GAGAL: akun 4201 bukan kontra-pendapatan.';
  end if;
end $$;

-- ======================= B. Alur aplikasi sebagai OWNER =======================

create temporary table test_ids (name text primary key, id uuid) on commit drop;
grant all on test_ids to authenticated;

-- Owner & admin uji. Owner asli (jika ada) diturunkan sementara; semuanya di-rollback di akhir.
update public.app_users set role = 'admin' where role = 'owner';
insert into public.app_users (email, full_name, role) values ('owner.test@kilas.local', 'Owner Test', 'owner')
on conflict (email) do update set role = 'owner', active = true;
insert into public.app_users (email, full_name, role) values ('staff.test@kilas.local', 'Staff Test', 'admin')
on conflict (email) do update set role = 'admin', active = true;
update public.app_settings set tax_rate = 0.11 where id;
-- Tarif baku untuk pengujian (owner mungkin sudah mengubahnya; dikembalikan oleh rollback).
update public.studio_rooms set hourly_rate = case code when 'ROOM-01' then 300000 when 'ROOM-02' then 500000 when 'ROOM-03' then 1200000 end
where code in ('ROOM-01', 'ROOM-02', 'ROOM-03');
update public.photobooth_packages set active = true where code in ('CLASSIC', 'BLOOM', 'NOIR');
update public.payment_methods set fee_percent = 0 where code in ('qris', 'transfer', 'cash');
insert into public.customers (full_name, phone) values ('Pelanggan Test', '000-test-0001');
insert into test_ids select 'customer', id from public.customers where phone = '000-test-0001';
insert into test_ids select 'classic', id from public.photobooth_packages where code = 'CLASSIC';
insert into test_ids select 'bloom', id from public.photobooth_packages where code = 'BLOOM';

set local role authenticated;
select set_config('request.jwt.claims',
  '{"sub":"11111111-1111-1111-1111-111111111111","email":"owner.test@kilas.local","role":"authenticated"}', true);

-- B1. Harga dihitung database dari tarif ruang x durasi (nilai dari browser diabaikan).
do $$ declare v_trx public.photobooth_transactions%rowtype; v_id uuid; v_failed boolean := false; begin
  insert into public.photobooth_transactions
    (customer_id, package_id, event_type, duration_minutes, package_price, discount, total_amount,
     transaction_date, event_start)
  values ((select id from test_ids where name = 'customer'), (select id from test_ids where name = 'classic'),
          'TEST Foto keluarga', 60, 1, 50000, 1, public.today_wib() - 301, now() - interval '300 days')
  returning id into v_id;
  insert into test_ids values ('trx1', v_id);
  select * into v_trx from public.photobooth_transactions where id = v_id;
  -- (300.000 x 1 jam - 50.000) x 1,11 = 277.500
  if v_trx.package_price <> 300000 or v_trx.tax_amount <> 27500 or v_trx.total_amount <> 277500 then
    raise exception 'TEST GAGAL: harga/pajak salah (% / % / %).', v_trx.package_price, v_trx.tax_amount, v_trx.total_amount;
  end if;
  if v_trx.event_end <> v_trx.event_start + interval '60 minutes' then
    raise exception 'TEST GAGAL: jam selesai sesi tidak dihitung.';
  end if;

  -- B2. DP sebagian.
  insert into public.photobooth_payments (transaction_id, amount, method) values (v_id, 100000, 'qris');
  select * into v_trx from public.photobooth_transactions where id = v_id;
  if v_trx.paid_amount <> 100000 or v_trx.payment_status <> 'Dibayar Sebagian' or v_trx.receivable_amount <> 177500 then
    raise exception 'TEST GAGAL: sinkron DP salah (%, %, %).', v_trx.paid_amount, v_trx.payment_status, v_trx.receivable_amount;
  end if;

  -- B3. Kelebihan bayar & pembayaran bertanggal masa depan ditolak.
  begin insert into public.photobooth_payments (transaction_id, amount, method) values (v_id, 200000, 'cash');
  exception when others then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: kelebihan bayar diterima.'; end if;
  v_failed := false;
  begin insert into public.photobooth_payments (transaction_id, amount, method, payment_date)
        values (v_id, 1000, 'cash', public.today_wib() + 1);
  exception when others then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: pembayaran tanggal masa depan diterima.'; end if;

  -- B4. Sesi selesai -> pendapatan diakui bersih (tanpa pajak, setelah diskon) ke Pendapatan Sewa Studio.
  update public.photobooth_transactions set service_status = 'Selesai' where id = v_id;
  select * into v_trx from public.photobooth_transactions where id = v_id;
  if v_trx.revenue_recognized <> 250000 then
    raise exception 'TEST GAGAL: pendapatan diakui % (harus 250000).', v_trx.revenue_recognized;
  end if;
  if not exists (select 1 from public.photobooth_journals j join public.photobooth_journal_lines l on l.journal_id = j.id
                 join public.photobooth_accounts a on a.id = l.account_id
                 where j.reference_id = v_id and j.source_event = 'service_completed' and a.code = '4001' and l.credit = 300000)
     or not exists (select 1 from public.photobooth_journals j join public.photobooth_journal_lines l on l.journal_id = j.id
                 join public.photobooth_accounts a on a.id = l.account_id
                 where j.reference_id = v_id and j.source_event = 'service_completed' and a.code = '4201' and l.debit = 50000) then
    raise exception 'TEST GAGAL: jurnal pengakuan pendapatan tidak sesuai (4001 bruto / 4201 diskon).';
  end if;

  -- B5. Pelunasan setelah selesai -> mengurangi Piutang.
  insert into public.photobooth_payments (transaction_id, amount, method) values (v_id, 177500, 'transfer');
  select * into v_trx from public.photobooth_transactions where id = v_id;
  if v_trx.payment_status <> 'Lunas' or v_trx.receivable_amount <> 0 then
    raise exception 'TEST GAGAL: pelunasan tidak tercatat.';
  end if;

  -- B6. Status Selesai tidak bisa dikembalikan.
  v_failed := false;
  begin update public.photobooth_transactions set service_status = 'Menunggu Pelaksanaan' where id = v_id;
  exception when others then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: status Selesai dapat dikembalikan.'; end if;
end $$;

-- B7. Jadwal bentrok di ruang yang sama ditolak; ruang lain di jam yang sama boleh.
do $$ declare v_failed boolean := false; v_start timestamptz := date_trunc('hour', now()) + interval '400 days'; begin
  insert into public.photobooth_transactions (customer_id, package_id, event_type, duration_minutes, package_price, total_amount, event_start)
  values ((select id from test_ids where name = 'customer'), (select id from test_ids where name = 'classic'), 'TEST Prewedding', 120, 0, 0, v_start);
  begin
    insert into public.photobooth_transactions (customer_id, package_id, event_type, duration_minutes, package_price, total_amount, event_start)
    values ((select id from test_ids where name = 'customer'), (select id from test_ids where name = 'classic'), 'TEST Bentrok', 60, 0, 0, v_start + interval '1 hour');
  exception when exclusion_violation then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: ruang yang sama dapat dipesan di jam bentrok.'; end if;
  insert into public.photobooth_transactions (customer_id, package_id, event_type, duration_minutes, package_price, total_amount, event_start)
  values ((select id from test_ids where name = 'customer'), (select id from test_ids where name = 'bloom'), 'TEST Ruang lain', 60, 0, 0, v_start + interval '1 hour');
end $$;

-- B8. Sesi yang belum berlangsung tidak bisa ditandai selesai; pembatalan dengan refund.
do $$ declare v_id uuid; v_trx public.photobooth_transactions%rowtype; v_failed boolean := false; begin
  select id into v_id from public.photobooth_transactions where event_type = 'TEST Prewedding';
  insert into public.photobooth_payments (transaction_id, amount, method) values (v_id, 200000, 'cash');

  begin update public.photobooth_transactions set service_status = 'Selesai' where id = v_id;
  exception when others then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: sesi masa depan dapat ditandai selesai.'; end if;

  v_failed := false;
  begin update public.photobooth_transactions set service_status = 'Dibatalkan' where id = v_id;
  exception when others then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: pembatalan langsung tanpa refund diterima.'; end if;

  perform public.photobooth_cancel_transaction(v_id, 'Acara batal', 'refund');
  select * into v_trx from public.photobooth_transactions where id = v_id;
  if v_trx.service_status <> 'Dibatalkan' or v_trx.payment_status <> 'Dikembalikan'
     or v_trx.paid_amount <> 0 or v_trx.receivable_amount <> 0 then
    raise exception 'TEST GAGAL: pembatalan/refund salah (%, %, %, %).',
      v_trx.service_status, v_trx.payment_status, v_trx.paid_amount, v_trx.receivable_amount;
  end if;

  -- Slot yang dibatalkan boleh dipesan lagi.
  insert into public.photobooth_transactions (customer_id, package_id, event_type, duration_minutes, package_price, total_amount, event_start)
  values (v_trx.customer_id, v_trx.package_id, 'TEST Pengganti', 60, 0, 0, v_trx.event_start);
end $$;

-- B9. Biaya MDR: kas diterima neto, selisihnya Beban Administrasi Bank/MDR.
do $$ declare v_id uuid; v_payment uuid; v_bank numeric; v_fee numeric; begin
  update public.payment_methods set fee_percent = 0.7 where code = 'qris';
  select id into v_id from public.photobooth_transactions where event_type = 'TEST Ruang lain';
  insert into public.photobooth_payments (transaction_id, amount, method) values (v_id, 100000, 'qris') returning id into v_payment;
  select sum(l.debit) filter (where a.code = '1003'), sum(l.debit) filter (where a.code = '5201') into v_bank, v_fee
  from public.photobooth_journals j join public.photobooth_journal_lines l on l.journal_id = j.id
  join public.photobooth_accounts a on a.id = l.account_id where j.reference_id = v_payment;
  if v_bank <> 99300 or v_fee <> 700 then raise exception 'TEST GAGAL: MDR tidak dijurnal (% / %).', v_bank, v_fee; end if;
end $$;

-- B10. Usaha non-PKP: tarif pajak 0 -> tanpa PPN dan tanpa baris Utang Pajak.
do $$ declare v_trx public.photobooth_transactions%rowtype; begin
  update public.app_settings set tax_rate = 0 where id;
  insert into public.photobooth_transactions (customer_id, package_id, event_type, duration_minutes, package_price, total_amount, transaction_date, event_start, service_status)
  values ((select id from test_ids where name = 'customer'), (select id from test_ids where name = 'bloom'), 'TEST Tanpa PPN', 90, 0, 0,
          public.today_wib() - 401, now() - interval '400 days', 'Selesai')
  returning * into v_trx;
  if v_trx.tax_amount <> 0 or v_trx.total_amount <> 750000 then
    raise exception 'TEST GAGAL: tarif pajak 0 tidak diterapkan (% / %).', v_trx.tax_amount, v_trx.total_amount;
  end if;
  if exists (select 1 from public.photobooth_journals j join public.photobooth_journal_lines l on l.journal_id = j.id
             join public.photobooth_accounts a on a.id = l.account_id where j.reference_id = v_trx.id and a.code = '2102') then
    raise exception 'TEST GAGAL: ada Utang Pajak padahal tarif pajak 0.';
  end if;
end $$;

-- B11. Owner pun tidak boleh menulis tabel jurnal langsung (hanya lewat fungsi posting).
do $$ declare v_failed boolean := false; begin
  begin insert into public.photobooth_journals (journal_number, description) values ('X-1', 'langsung');
  exception when insufficient_privilege then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: jurnal dapat ditulis langsung.'; end if;
end $$;

-- ======================= C. ADMIN (staf) =======================

select set_config('request.jwt.claims',
  '{"sub":"33333333-3333-3333-3333-333333333333","email":"staff.test@kilas.local","role":"authenticated"}', true);

do $$ declare v_failed boolean; v_id uuid; v_past uuid; v_trx public.photobooth_transactions%rowtype; v_count int;
              v_rule uuid; v_payment public.photobooth_payments%rowtype; v_tax numeric; begin
  select id into v_rule from public.discount_rules where code = 'PELAJAR';

  -- C1. Diskon manual ditolak; promo resmi dihitung database.
  v_failed := false;
  begin
    insert into public.photobooth_transactions (customer_id, package_id, event_type, duration_minutes, package_price, discount, total_amount, event_start)
    values ((select id from test_ids where name = 'customer'), (select id from test_ids where name = 'classic'), 'TEST Diskon manual', 60, 0, 50000, 0,
            date_trunc('hour', now()) + interval '500 days');
  exception when insufficient_privilege then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: admin dapat memberi diskon manual.'; end if;

  insert into public.photobooth_transactions (customer_id, package_id, event_type, duration_minutes, package_price, total_amount, event_start, discount_rule_id)
  values ((select id from test_ids where name = 'customer'), (select id from test_ids where name = 'classic'), 'TEST Promo', 120, 0, 0,
          date_trunc('hour', now()) + interval '500 days', v_rule)
  returning * into v_trx;
  if v_trx.discount_amount <> 60000 or v_trx.recorded_by <> 'staff.test@kilas.local' then
    raise exception 'TEST GAGAL: promo/pencatat salah (% / %).', v_trx.discount_amount, v_trx.recorded_by;
  end if;
  v_id := v_trx.id;

  -- C2. Admin mencatat pembayaran; pencatat terisi otomatis.
  insert into public.photobooth_payments (transaction_id, amount, method) values (v_id, 100000, 'cash') returning * into v_payment;
  if v_payment.recorded_by <> 'staff.test@kilas.local' then raise exception 'TEST GAGAL: pencatat pembayaran kosong.'; end if;

  -- C3. Admin tidak dapat mengubah harga/diskon/jadwal, membatalkan, atau memanggil fungsi pembatalan.
  v_failed := false;
  begin update public.photobooth_transactions set duration_minutes = 60 where id = v_id;
  exception when insufficient_privilege then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: admin dapat mengubah durasi/harga.'; end if;
  v_failed := false;
  begin perform public.photobooth_cancel_transaction(v_id, 'Batal sendiri', 'refund');
  exception when insufficient_privilege then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: admin dapat membatalkan transaksi.'; end if;

  -- C4. Admin mengajukan pembatalan; pengajuan ganda ditolak.
  insert into public.approval_requests (transaction_id, kind, settlement, reason)
  values (v_id, 'cancel', 'refund', 'Pelanggan sakit, minta refund');
  v_failed := false;
  begin insert into public.approval_requests (transaction_id, kind, settlement, reason)
        values (v_id, 'cancel', 'refund', 'Pengajuan kedua');
  exception when unique_violation then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: pengajuan ganda diterima.'; end if;
  v_failed := false;
  begin update public.approval_requests set status = 'approved' where transaction_id = v_id;
        get diagnostics v_count = row_count;
        if v_count = 0 then v_failed := true; end if;
  exception when others then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: admin dapat menyetujui pengajuan sendiri.'; end if;
  begin perform public.decide_approval_request((select id from public.approval_requests where transaction_id = v_id), true, null);
        raise exception 'TEST GAGAL: admin dapat memutuskan pengajuan.';
  exception when insufficient_privilege then null; end;

  -- C5. Admin dapat menandai sesi lampau selesai.
  insert into public.photobooth_transactions (customer_id, package_id, event_type, duration_minutes, package_price, total_amount, transaction_date, event_start)
  values ((select id from test_ids where name = 'customer'), (select id from test_ids where name = 'bloom'), 'TEST Staf selesai', 60, 0, 0,
          public.today_wib() - 501, now() - interval '500 days')
  returning id into v_past;
  update public.photobooth_transactions set service_status = 'Selesai' where id = v_past;
  if (select service_status from public.photobooth_transactions where id = v_past) <> 'Selesai' then
    raise exception 'TEST GAGAL: admin tidak dapat menandai sesi selesai.';
  end if;

  -- C6. Jurnal: admin melihat jurnal transaksi/pembayaran, tidak melihat jurnal manual; tidak bisa posting manual.
  select count(*) into v_count from public.photobooth_journals where reference_id = v_payment.id;
  if v_count = 0 then raise exception 'TEST GAGAL: admin tidak dapat melihat jurnal pembayarannya.'; end if;
  select count(*) into v_count from public.photobooth_journals where source_event in ('test_posted', 'reversal', 'dp_received');
  if v_count > 0 then raise exception 'TEST GAGAL: admin dapat melihat jurnal manual.'; end if;
  v_failed := false;
  begin
    perform public.post_journal(jsonb_build_object('description','Manual staf','source_event','test_staff'),
      jsonb_build_array(jsonb_build_object('account_code','1001','debit',1,'credit',0),
                        jsonb_build_object('account_code','4001','debit',0,'credit',1)));
  exception when insufficient_privilege then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: admin dapat memposting jurnal manual.'; end if;

  -- C7. Admin tidak dapat mengubah pengaturan pajak, tarif, promo, atau pengguna; hanya melihat akunnya sendiri.
  select tax_rate into v_tax from public.app_settings;
  update public.app_settings set tax_rate = 0.5 where id;
  update public.studio_rooms set hourly_rate = 1 where code = 'ROOM-01';
  update public.discount_rules set value = 99 where code = 'PELAJAR';
  if (select tax_rate from public.app_settings) <> v_tax
     or exists (select 1 from public.studio_rooms where hourly_rate = 1)
     or exists (select 1 from public.discount_rules where value = 99) then
    raise exception 'TEST GAGAL: admin dapat mengubah pengaturan/tarif/promo.';
  end if;
  select count(*) into v_count from public.app_users;
  if v_count <> 1 then raise exception 'TEST GAGAL: admin melihat % pengguna (harus 1).', v_count; end if;
  select count(*) into v_count from public.accounting_periods;
  if v_count > 0 then raise exception 'TEST GAGAL: admin melihat periode akuntansi.'; end if;
  insert into test_ids values ('staff_trx', v_id);
end $$;

-- C8. Owner menyetujui pengajuan -> transaksi batal & DP dikembalikan otomatis.
select set_config('request.jwt.claims',
  '{"sub":"11111111-1111-1111-1111-111111111111","email":"owner.test@kilas.local","role":"authenticated"}', true);
do $$ declare v_trx public.photobooth_transactions%rowtype; v_req public.approval_requests%rowtype; v_failed boolean := false; begin
  select * into v_req from public.approval_requests where transaction_id = (select id from test_ids where name = 'staff_trx');
  perform public.decide_approval_request(v_req.id, true, 'Disetujui');
  select * into v_trx from public.photobooth_transactions where id = v_req.transaction_id;
  select * into v_req from public.approval_requests where id = v_req.id;
  if v_trx.service_status <> 'Dibatalkan' or v_trx.payment_status <> 'Dikembalikan' or v_req.status <> 'approved'
     or v_req.decided_by <> 'owner.test@kilas.local' then
    raise exception 'TEST GAGAL: persetujuan owner tidak dijalankan (%, %, %).', v_trx.service_status, v_trx.payment_status, v_req.status;
  end if;
  -- Hanya satu owner.
  begin insert into public.app_users (email, role) values ('owner2.test@kilas.local', 'owner');
  exception when unique_violation then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: owner kedua dapat dibuat.'; end if;
  -- Owner tidak dapat menonaktifkan dirinya sendiri.
  v_failed := false;
  begin update public.app_users set active = false where email = 'owner.test@kilas.local';
  exception when others then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: owner dapat menonaktifkan diri sendiri.'; end if;
end $$;

-- ======================= D. Pengguna login yang TIDAK terdaftar =======================

select set_config('request.jwt.claims',
  '{"sub":"22222222-2222-2222-2222-222222222222","email":"orang.lain@contoh.com","role":"authenticated"}', true);

do $$ declare v_count int; v_failed boolean := false; begin
  select count(*) into v_count from public.customers;
  if v_count > 0 then raise exception 'TEST GAGAL: pengguna tak terdaftar dapat membaca % pelanggan.', v_count; end if;
  select count(*) into v_count from public.photobooth_journals;
  if v_count > 0 then raise exception 'TEST GAGAL: pengguna tak terdaftar dapat membaca jurnal.'; end if;
  begin
    perform public.post_journal(jsonb_build_object('description','Hack','source_event','test_hack'),
      jsonb_build_array(jsonb_build_object('account_code','1001','debit',1,'credit',0),
                        jsonb_build_object('account_code','4001','debit',0,'credit',1)));
  exception when others then v_failed := true; end;
  if not v_failed then raise exception 'TEST GAGAL: pengguna tak terdaftar dapat memposting jurnal.'; end if;
end $$;

reset role;

-- ======================= E. Integritas akhir =======================

do $$ declare v_bad int; begin
  select count(*) into v_bad from (
    select journal_id from public.photobooth_journal_lines group by journal_id having sum(debit) <> sum(credit)
  ) s;
  if v_bad > 0 then raise exception 'TEST GAGAL: % jurnal tidak seimbang.', v_bad; end if;
  if exists (select 1 from public.photobooth_journals where period_id is null and source_event <> 'manual') then
    raise exception 'TEST GAGAL: ada jurnal baru tanpa periode.';
  end if;
end $$;

do $$ begin
  if has_function_privilege('anon', 'public.post_journal(jsonb,jsonb)', 'execute') then
    raise exception 'TEST GAGAL: anon dapat menjalankan post_journal.';
  end if;
end $$;

select 'Semua test lulus' as hasil;
rollback;
