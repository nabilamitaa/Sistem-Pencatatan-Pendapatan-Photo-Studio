-- Repair migration untuk akuntansi Kilas Studio (pendapatan sewa ruang foto studio).
-- Jalankan SETELAH backend/schema.sql (file itu membuat app_users beserta peran owner/admin,
-- is_owner(), today_wib(), app_settings, discount_rules, approval_requests, dan
-- kilas_apply_admin_policies() yang dipakai di sini). Aman dijalankan ulang (idempotent):
-- data pelanggan, ruangan, reservasi, transaksi, pembayaran, dan jurnal lama dipertahankan.
--
-- Isi:
--   1. Tipe enum dan Chart of Accounts
--   2. Periode akuntansi dan metode pembayaran
--   3. Kolom tambahan reservasi lama (pajak/diskon/piutang)
--   4. Kolom tambahan transaksi photobooth (pajak/diskon, piutang sadar-pembatalan)
--   5. Jurnal: kolom siklus hidup, proteksi jurnal posted, posting & reversal
--   6. Fungsi posting per event
--   7. Otomatisasi photobooth: sinkron pembayaran, jurnal penerimaan,
--      pengakuan pendapatan, pembatalan (refund / hangus)
--   8. Sinkron pembayaran reservasi lama dan pendapatan dari jurnal
--   9. RLS, grant, dan pembatasan EXECUTE fungsi

create extension if not exists pgcrypto;
create extension if not exists btree_gist;

create sequence if not exists public.photobooth_transaction_sequence;
create sequence if not exists public.photobooth_payment_sequence;
create sequence if not exists public.photobooth_journal_sequence;

-- ===================== 1. Enum & Chart of Accounts =====================

do $$ begin
  create type public.account_type as enum ('asset','liability','equity','revenue','expense');
exception when duplicate_object then null; end $$;
do $$ begin
  create type public.normal_balance_type as enum ('debit','credit');
exception when duplicate_object then null; end $$;
do $$ begin
  create type public.accounting_period_status as enum ('open','closed');
exception when duplicate_object then null; end $$;
do $$ begin
  create type public.payment_type as enum ('dp','pelunasan','full','refund');
exception when duplicate_object then null; end $$;

alter table public.photobooth_accounts add column if not exists parent_id uuid references public.photobooth_accounts(id);
-- Akun kontra (mis. Diskon Penjualan = kontra pendapatan) bersaldo normal kebalikan dari jenisnya.
alter table public.photobooth_accounts add column if not exists is_contra boolean not null default false;

-- CHECK berbasis teks harus dibuang dulu; jika tidak, ALTER TYPE gagal
-- ("operator does not exist: account_type = text").
alter table public.photobooth_accounts drop constraint if exists photobooth_accounts_type_check;
alter table public.photobooth_accounts drop constraint if exists photobooth_accounts_normal_balance_check;
alter table public.photobooth_accounts drop constraint if exists photobooth_accounts_normal_balance_consistent;
alter table public.photobooth_accounts
  alter column type type public.account_type using type::text::public.account_type;
alter table public.photobooth_accounts
  alter column normal_balance type public.normal_balance_type using normal_balance::text::public.normal_balance_type;

-- Nama akun sama persis dengan schema.sql.
insert into public.photobooth_accounts (code, name, type, normal_balance, is_contra) values
  ('1001','Kas','asset','debit',false),
  ('1002','Bank','asset','debit',false),
  ('1003','QRIS Clearing','asset','debit',false),
  ('1101','Piutang Usaha','asset','debit',false),
  ('2101','Pendapatan Diterima di Muka','liability','credit',false),
  ('2102','Utang Pajak','liability','credit',false),
  ('4001','Pendapatan Sewa Studio','revenue','credit',false),
  ('4101','Pendapatan Jasa Photobooth','revenue','credit',false),
  ('4102','Pendapatan Add-on','revenue','credit',false),
  ('4201','Diskon Penjualan','revenue','debit',true),
  ('4901','Pendapatan Lain-lain Pembatalan','revenue','credit',false),
  ('5201','Beban Administrasi Bank/MDR','expense','debit',false)
on conflict (code) do update
set name = excluded.name, type = excluded.type, normal_balance = excluded.normal_balance, is_contra = excluded.is_contra;

update public.photobooth_accounts set is_contra = (code = '4201') where is_contra is distinct from (code = '4201');

alter table public.photobooth_accounts add constraint photobooth_accounts_normal_balance_consistent
  check (
    (not is_contra and ((type in ('asset','expense') and normal_balance = 'debit')
                     or (type in ('liability','equity','revenue') and normal_balance = 'credit')))
    or (is_contra and ((type in ('asset','expense') and normal_balance = 'credit')
                    or (type in ('liability','equity','revenue') and normal_balance = 'debit')))
  );

-- ===================== 2. Periode akuntansi & metode pembayaran =====================

create table if not exists public.accounting_periods (
  id uuid primary key default gen_random_uuid(),
  start_date date not null,
  end_date date not null,
  status public.accounting_period_status not null default 'open',
  created_at timestamptz not null default now(),
  check (start_date <= end_date)
);
create unique index if not exists accounting_periods_range_key
  on public.accounting_periods (start_date, end_date);

insert into public.accounting_periods (start_date, end_date, status)
select date_trunc('month', public.today_wib())::date,
       (date_trunc('month', public.today_wib()) + interval '1 month' - interval '1 day')::date,
       'open'
where not exists (
  select 1 from public.accounting_periods where public.today_wib() between start_date and end_date
);

create table if not exists public.payment_methods (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  name text not null,
  account_id uuid not null references public.photobooth_accounts(id),
  fee_percent numeric(14,4) not null default 0 check (fee_percent >= 0),
  active boolean not null default true,
  created_at timestamptz not null default now()
);

insert into public.payment_methods (code, name, account_id)
select v.code, v.name, a.id
from (values
        ('cash', 'Tunai', '1001'),
        ('transfer', 'Transfer Bank', '1002'),
        ('qris', 'QRIS', '1003'),
        ('card', 'Kartu', '1002'),
        ('other', 'Metode Lain', '1001')
     ) as v(code, name, account_code)
join public.photobooth_accounts a on a.code = v.account_code
on conflict (code) do nothing;

-- ===================== 3. Reservasi lama =====================

-- Pembayaran reservasi: tipe & metode. Satu reservasi kini boleh punya beberapa pembayaran.
alter table public.payments add column if not exists payment_type public.payment_type;
alter table public.payments add column if not exists payment_method_id uuid references public.payment_methods(id);
update public.payments p set
  payment_type = coalesce(p.payment_type,
                          case when p.status = 'refunded' then 'refund'::public.payment_type
                               else 'full'::public.payment_type end),
  payment_method_id = coalesce(p.payment_method_id,
                               (select pm.id from public.payment_methods pm where pm.code = coalesce(p.method, 'cash')))
where p.payment_type is null or p.payment_method_id is null;
alter table public.payments alter column payment_type set default 'full';
alter table public.payments alter column payment_type set not null;

do $$ declare c record; begin
  for c in select conname from pg_constraint
    where conrelid = 'public.payments'::regclass and contype = 'u'
      and pg_get_constraintdef(oid) like '%reservation_id%'
  loop execute format('alter table public.payments drop constraint %I', c.conname); end loop;
end $$;

-- Status reservasi tetap teks (konversi ke enum bentrok dengan CHECK & exclusion
-- constraint lama dan sebelumnya gagal diam-diam). Nilai baru: pending & no_show.
alter table public.reservations drop constraint if exists reservations_status_check;
update public.reservations set status = 'pending'
where status is null or status not in ('pending','confirmed','completed','cancelled','no_show');
alter table public.reservations add constraint reservations_status_check
  check (status in ('pending','confirmed','completed','cancelled','no_show'));

alter table public.reservations add column if not exists hourly_rate_snapshot numeric(14,2);
alter table public.reservations add column if not exists subtotal numeric(14,2);
alter table public.reservations add column if not exists discount_amount numeric(14,2) not null default 0;
alter table public.reservations add column if not exists tax_amount numeric(14,2) not null default 0;
alter table public.reservations add column if not exists total_amount numeric(14,2);
alter table public.reservations add column if not exists paid_amount numeric(14,2) not null default 0;
alter table public.reservations add column if not exists receivable_amount numeric(14,2);
alter table public.reservations add column if not exists revenue_recognized numeric(14,2) not null default 0;
alter table public.reservations add column if not exists payment_status text not null default 'Belum Dibayar';
alter table public.reservations drop constraint if exists reservations_payment_status_check;
alter table public.reservations add constraint reservations_payment_status_check
  check (payment_status in ('Belum Dibayar','Dibayar Sebagian','Lunas','Dikembalikan'));

-- Backfill data lama TANPA pajak (harga historis tidak boleh naik 11% diam-diam).
-- Trigger dibuang dulu agar backfill tidak memicu perhitungan ulang.
drop trigger if exists reservations_set_tax on public.reservations;
update public.reservations r set
  hourly_rate_snapshot = coalesce(r.hourly_rate_snapshot,
                                  (select sr.hourly_rate from public.studio_rooms sr where sr.id = r.room_id), 0),
  subtotal = coalesce(r.subtotal, r.total_price, 0),
  total_amount = coalesce(r.total_amount, r.total_price, 0),
  paid_amount = coalesce((select sum(p.amount) from public.payments p
                          where p.reservation_id = r.id and p.status = 'paid'), 0)
where r.subtotal is null or r.total_amount is null or r.hourly_rate_snapshot is null;
update public.reservations
set receivable_amount = case when status = 'cancelled' then 0 else greatest(total_amount - paid_amount, 0) end,
    payment_status = case
      when status = 'cancelled' and exists (select 1 from public.payments p
                                            where p.reservation_id = reservations.id and p.status = 'refunded')
        then 'Dikembalikan'
      when paid_amount <= 0 then 'Belum Dibayar'
      when paid_amount < total_amount then 'Dibayar Sebagian'
      else 'Lunas' end
where receivable_amount is null;
alter table public.reservations alter column hourly_rate_snapshot set not null;
alter table public.reservations alter column subtotal set not null;
alter table public.reservations alter column total_amount set not null;
alter table public.reservations alter column receivable_amount set not null;

update public.reservations set ends_at = starts_at + duration_minutes * interval '1 minute'
where ends_at is distinct from starts_at + duration_minutes * interval '1 minute';
alter table public.reservations drop constraint if exists reservations_ends_at_consistent;
alter table public.reservations add constraint reservations_ends_at_consistent
  check (ends_at = starts_at + duration_minutes * interval '1 minute');
alter table public.reservations drop constraint if exists reservations_paid_lte_total;
alter table public.reservations add constraint reservations_paid_lte_total check (paid_amount <= total_amount);

-- Hitung subtotal, pajak 11%, total, dan piutang. Hanya dihitung ulang saat baris baru
-- atau saat komponen harga berubah — BUKAN saat paid_amount berubah — sehingga
-- reservasi historis tanpa pajak tidak ikut berubah ketika dibayar.
-- total_price (kolom lama) disamakan dengan total_amount agar tagihan di tabel payments konsisten.
create or replace function public.set_reservation_tax()
returns trigger language plpgsql set search_path = public as $$
declare
  v_recompute boolean := false;
  v_base numeric(14,2);
begin
  if tg_op = 'INSERT' then
    if new.hourly_rate_snapshot is null then
      select hourly_rate into new.hourly_rate_snapshot from public.studio_rooms where id = new.room_id;
    end if;
    if new.subtotal is null then
      new.subtotal := round(coalesce(new.hourly_rate_snapshot, 0) * new.duration_minutes / 60.0, 2);
    end if;
    v_recompute := true;
  else
    if new.room_id is distinct from old.room_id or new.duration_minutes is distinct from old.duration_minutes then
      select hourly_rate into new.hourly_rate_snapshot from public.studio_rooms where id = new.room_id;
      new.subtotal := round(coalesce(new.hourly_rate_snapshot, 0) * new.duration_minutes / 60.0, 2);
      v_recompute := true;
    elsif new.subtotal is distinct from old.subtotal or new.discount_amount is distinct from old.discount_amount then
      v_recompute := true;
    end if;
  end if;

  if v_recompute then
    v_base := greatest(coalesce(new.subtotal, 0) - coalesce(new.discount_amount, 0), 0);
    new.tax_amount := round(v_base * 0.11, 2);
    new.total_amount := v_base + new.tax_amount;
    if new.total_amount > 0 then
      new.total_price := new.total_amount;
    end if;
  end if;

  if tg_op = 'UPDATE' and new.total_amount is distinct from old.total_amount and coalesce(old.paid_amount, 0) > 0 then
    raise exception 'Reservasi ini sudah dibayar, sehingga harganya tidak dapat diubah. Batalkan lalu buat reservasi baru.'
      using errcode = 'P0001';
  end if;

  new.receivable_amount := case when new.status = 'cancelled' then 0
                                else greatest(new.total_amount - coalesce(new.paid_amount, 0), 0) end;
  return new;
end $$;
create trigger reservations_set_tax
before insert or update on public.reservations
for each row execute function public.set_reservation_tax();

-- Exclusion constraint: hanya status aktif yang mengunci jadwal ruangan.
alter table public.reservations drop constraint if exists reservations_no_room_overlap;
alter table public.reservations add constraint reservations_no_room_overlap
  exclude using gist (room_id with =, tstzrange(starts_at, ends_at, '[)') with &&)
  where (status in ('pending','confirmed'));

-- ===================== 4. Transaksi photobooth =====================

alter table public.photobooth_transactions add column if not exists tax_amount numeric(14,2) not null default 0;
alter table public.photobooth_transactions add column if not exists discount_amount numeric(14,2) not null default 0;
-- Jadwal sesi: jam mulai & selesai (WIB disimpan sebagai timestamptz) agar ruang tidak dipesan ganda.
alter table public.photobooth_transactions add column if not exists event_start timestamptz;
alter table public.photobooth_transactions add column if not exists event_end timestamptz;
-- Promo yang dipakai (diskon admin harus berasal dari promo resmi) dan jejak pencatat.
alter table public.photobooth_transactions add column if not exists discount_rule_id uuid references public.discount_rules(id);
alter table public.photobooth_transactions add column if not exists discount_label text;
alter table public.photobooth_transactions add column if not exists recorded_by text;
alter table public.photobooth_transactions alter column transaction_date set default public.today_wib();
alter table public.photobooth_transactions drop constraint if exists photobooth_transactions_duration_step;
alter table public.photobooth_transactions add constraint photobooth_transactions_duration_step
  check (duration_minutes between 30 and 720 and duration_minutes % 30 = 0) not valid;

-- Backfill diskon dari kolom lama tanpa memicu trigger hitung ulang.
drop trigger if exists photobooth_set_tax on public.photobooth_transactions;
update public.photobooth_transactions
set discount_amount = discount
where discount_amount = 0 and discount > 0;

-- Piutang transaksi yang dibatalkan harus 0. Kolom generated dibuat ulang jika
-- ekspresinya belum memperhitungkan status pembatalan.
do $$ declare v_expr text; begin
  select pg_get_expr(d.adbin, d.adrelid) into v_expr
  from pg_attribute a
  left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
  where a.attrelid = 'public.photobooth_transactions'::regclass
    and a.attname = 'receivable_amount' and a.attnum > 0 and not a.attisdropped
    and a.attgenerated = 's';
  if v_expr is null or v_expr not like '%Dibatalkan%' then
    alter table public.photobooth_transactions drop column if exists receivable_amount;
    alter table public.photobooth_transactions add column receivable_amount numeric(14,2)
      generated always as (
        case when service_status = 'Dibatalkan' then 0
             else greatest(total_amount - paid_amount, 0) end
      ) stored;
  end if;
end $$;

alter table public.photobooth_transactions drop constraint if exists photobooth_transactions_paid_lte_total;
alter table public.photobooth_transactions add constraint photobooth_transactions_paid_lte_total
  check (paid_amount <= total_amount);

-- Harga, pajak, jadwal, dan transisi status dihitung/dijaga di database (bukan dipercaya dari browser):
--   package_price = tarif ruang per jam x durasi / 60
--   tax_amount    = (package_price - diskon) x app_settings.tax_rate
--   event_end     = event_start + durasi; event_date = tanggal WIB dari event_start
-- Catatan: kolom generated (receivable_amount) tidak boleh diisi di trigger BEFORE.
create or replace function public.set_photobooth_tax()
returns trigger language plpgsql set search_path = public as $$
declare
  v_recompute boolean := false;
  v_base numeric(14,2);
  v_rate numeric(14,2);
  v_active boolean;
  v_tax_rate numeric(6,4);
  v_rule public.discount_rules%rowtype;
  v_privileged boolean := public.is_owner_or_system();
  v_ignored text[] := array['service_status', 'notes', 'updated_at', 'paid_amount', 'payment_status',
                            'revenue_recognized', 'receivable_amount'];
begin
  if tg_op = 'INSERT' then
    -- Pencatat diambil dari sesi login (tidak dapat dipalsukan dari browser).
    new.recorded_by := coalesce(lower(auth.jwt() ->> 'email'), new.recorded_by);
    new.discount_amount := greatest(coalesce(new.discount_amount, 0), coalesce(new.discount, 0));
    if new.discount_rule_id is null and new.discount_amount > 0 and not v_privileged then
      raise exception 'Admin hanya dapat memberi diskon melalui promo resmi.' using errcode = '42501';
    end if;
    v_recompute := true;
    if new.service_status = 'Dibatalkan' then
      raise exception 'Transaksi baru tidak dapat langsung berstatus Dibatalkan.' using errcode = 'P0001';
    end if;
    select price, active into v_rate, v_active from public.photobooth_packages where id = new.package_id;
    if not coalesce(v_active, false) then
      raise exception 'Ruang/paket yang dipilih tidak aktif.' using errcode = 'P0001';
    end if;
  else
    -- Admin hanya boleh mengubah status sesi (menandai selesai) dan catatan. Perubahan lain oleh
    -- trigger internal (sinkron pembayaran, pengakuan pendapatan) tetap diizinkan.
    if pg_trigger_depth() = 1 and not v_privileged then
      if (to_jsonb(new) - v_ignored) is distinct from (to_jsonb(old) - v_ignored) then
        raise exception 'Admin hanya dapat menandai sesi selesai. Perubahan lain harus diajukan ke owner.' using errcode = '42501';
      end if;
      if new.service_status is distinct from old.service_status and new.service_status <> 'Selesai' then
        raise exception 'Pembatalan oleh admin harus diajukan ke owner.' using errcode = '42501';
      end if;
    end if;
    if new.recorded_by is distinct from old.recorded_by and pg_trigger_depth() = 1 and auth.uid() is not null then
      raise exception 'Pencatat transaksi tidak dapat diubah.' using errcode = 'P0001';
    end if;
    if new.discount is distinct from old.discount and new.discount_amount is not distinct from old.discount_amount then
      new.discount_amount := new.discount;
    end if;
    if new.package_id is distinct from old.package_id or new.duration_minutes is distinct from old.duration_minutes
       or new.package_price is distinct from old.package_price or new.discount_amount is distinct from old.discount_amount
       or new.event_start is distinct from old.event_start or new.discount_rule_id is distinct from old.discount_rule_id then
      if old.service_status <> 'Menunggu Pelaksanaan' then
        raise exception 'Transaksi yang sudah selesai atau dibatalkan tidak dapat diubah harga/jadwalnya.' using errcode = 'P0001';
      end if;
      v_recompute := true;
      select price into v_rate from public.photobooth_packages where id = new.package_id;
    end if;

    if new.service_status is distinct from old.service_status then
      if old.service_status = 'Selesai' then
        raise exception 'Transaksi yang sudah selesai tidak dapat diubah statusnya; gunakan reversal jurnal.' using errcode = 'P0001';
      elsif old.service_status = 'Dibatalkan' then
        raise exception 'Transaksi yang sudah dibatalkan tidak dapat diaktifkan kembali.' using errcode = 'P0001';
      elsif new.service_status = 'Dibatalkan'
            and coalesce(current_setting('kilas.allow_cancel', true), '') <> 'on' then
        raise exception 'Gunakan fungsi photobooth_cancel_transaction untuk membatalkan transaksi.' using errcode = 'P0001';
      end if;
    end if;
    new.updated_at := now();
  end if;

  -- Jadwal
  if new.event_start is not null then
    new.event_end := new.event_start + make_interval(mins => new.duration_minutes);
    new.event_date := (new.event_start at time zone 'Asia/Jakarta')::date;
  else
    new.event_end := null;
  end if;
  -- Validasi tanggal hanya saat data dibuat atau tanggalnya diubah (bukan saat pembayaran
  -- memperbarui paid_amount), agar data lama tidak menghalangi transaksi berikutnya.
  if tg_op = 'INSERT' or new.event_start is distinct from old.event_start
     or new.event_date is distinct from old.event_date or new.transaction_date is distinct from old.transaction_date then
    if new.event_date is not null and new.event_date < new.transaction_date then
      raise exception 'Tanggal sesi tidak boleh sebelum tanggal transaksi.' using errcode = 'P0001';
    end if;
    if new.transaction_date > public.today_wib() then
      raise exception 'Tanggal transaksi tidak boleh di masa depan.' using errcode = 'P0001';
    end if;
  end if;

  -- Pendapatan hanya boleh diakui setelah sesi selesai dilaksanakan.
  if new.service_status = 'Selesai' and (tg_op = 'INSERT' or old.service_status <> 'Selesai') then
    if coalesce(new.event_end, (new.event_date + 1)::timestamp at time zone 'Asia/Jakarta') > now() then
      raise exception 'Sesi belum berakhir, sehingga belum dapat ditandai selesai.' using errcode = 'P0001';
    end if;
  end if;

  if v_recompute then
    if v_rate is not null then
      new.package_price := round(v_rate * new.duration_minutes / 60.0, 2);
    end if;
    -- Promo: potongan dihitung dari aturan promo yang berlaku pada tanggal transaksi.
    if new.discount_rule_id is not null then
      select * into v_rule from public.discount_rules where id = new.discount_rule_id;
      if not found or not v_rule.active
         or (v_rule.valid_from is not null and new.transaction_date < v_rule.valid_from)
         or (v_rule.valid_until is not null and new.transaction_date > v_rule.valid_until) then
        raise exception 'Promo tidak aktif atau tidak berlaku pada tanggal transaksi.' using errcode = 'P0001';
      end if;
      if new.duration_minutes < v_rule.min_duration_minutes then
        raise exception 'Promo % hanya untuk sesi minimal % menit.', v_rule.code, v_rule.min_duration_minutes using errcode = 'P0001';
      end if;
      new.discount_amount := least(new.package_price,
        case when v_rule.kind = 'percent' then round(new.package_price * v_rule.value / 100, 0) else v_rule.value end);
      new.discount_label := v_rule.code || ' - ' || v_rule.name;
    elsif new.discount_amount > 0 then
      new.discount_label := 'Diskon manual owner';
    else
      new.discount_label := null;
    end if;
    if new.discount_amount > new.package_price then
      raise exception 'Diskon (%) melebihi harga sewa (%).', new.discount_amount, new.package_price using errcode = 'P0001';
    end if;
    new.discount := new.discount_amount;
    select tax_rate into v_tax_rate from public.app_settings where id;
    v_base := new.package_price - new.discount_amount;
    new.tax_amount := round(v_base * coalesce(v_tax_rate, 0), 2);
    new.total_amount := v_base + new.tax_amount;
  end if;
  return new;
end $$;
create trigger photobooth_set_tax
before insert or update on public.photobooth_transactions
for each row execute function public.set_photobooth_tax();

-- Satu ruang tidak boleh dipakai dua sesi aktif yang jamnya beririsan.
alter table public.photobooth_transactions drop constraint if exists photobooth_transactions_no_room_overlap;
alter table public.photobooth_transactions add constraint photobooth_transactions_no_room_overlap
  exclude using gist (package_id with =, tstzrange(event_start, event_end, '[)') with &&)
  where (service_status <> 'Dibatalkan' and event_start is not null);

-- ===================== 5. Jurnal =====================

alter table public.photobooth_journals add column if not exists source_event text not null default 'manual';
alter table public.photobooth_journals add column if not exists posted_at timestamptz;
alter table public.photobooth_journals add column if not exists created_by uuid;
alter table public.photobooth_journals add column if not exists reversed_journal_id uuid references public.photobooth_journals(id);
alter table public.photobooth_journals add column if not exists period_id uuid references public.accounting_periods(id);

alter table public.photobooth_journal_lines add column if not exists memo text;
-- Constraint debit/kredit sudah ada di schema.sql (journal_line_debit_or_credit); duplikatnya dibuang.
alter table public.photobooth_journal_lines drop constraint if exists photobooth_journal_lines_debit_credit_check;

create unique index if not exists photobooth_journals_event_unique
  on public.photobooth_journals (reference_type, reference_id, source_event)
  where reference_id is not null;

-- Proteksi: trigger dibuang dulu agar backfill posted_at di bawah tidak ditolak saat migration dijalankan ulang.
drop trigger if exists protect_posted_journal on public.photobooth_journals;
drop trigger if exists protect_posted_journal_line on public.photobooth_journal_lines;
update public.photobooth_journals set posted_at = created_at where is_posted and posted_at is null;

create or replace function public.prevent_posted_journal_mutation()
returns trigger language plpgsql set search_path = public as $$
begin
  if tg_op = 'UPDATE' and old.is_posted then
    raise exception 'Jurnal posted tidak dapat diubah; gunakan reversal.' using errcode = 'P0001';
  end if;
  if tg_op = 'DELETE' and old.is_posted then
    raise exception 'Jurnal posted tidak dapat dihapus; gunakan reversal.' using errcode = 'P0001';
  end if;
  if tg_op = 'UPDATE' then return new; end if;
  return old;
end $$;
create trigger protect_posted_journal
before update or delete on public.photobooth_journals
for each row execute function public.prevent_posted_journal_mutation();

create or replace function public.prevent_posted_journal_line_mutation()
returns trigger language plpgsql set search_path = public as $$
declare v_posted boolean;
begin
  select j.is_posted into v_posted from public.photobooth_journals j where j.id = old.journal_id;
  if coalesce(v_posted, false) then
    raise exception 'Baris jurnal posted tidak dapat diubah/dihapus.' using errcode = 'P0001';
  end if;
  if tg_op = 'UPDATE' then return new; end if;
  return old;
end $$;
create trigger protect_posted_journal_line
before update or delete on public.photobooth_journal_lines
for each row execute function public.prevent_posted_journal_line_mutation();

-- Mengembalikan id periode untuk tanggal jurnal (null jika belum ada periode) dan
-- menolak posting ke periode tertutup.
-- Mengembalikan id periode untuk tanggal jurnal dan menolak posting ke periode tertutup.
-- Jika bulan tersebut belum punya periode, periode bulanan "open" dibuat otomatis
-- sehingga setiap jurnal selalu terikat ke satu periode.
drop function if exists public.validate_journal_period(uuid, date);
create function public.validate_journal_period(p_period_id uuid, p_date date)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_period public.accounting_periods%rowtype;
begin
  if p_period_id is not null then
    select * into v_period from public.accounting_periods where id = p_period_id;
    if not found then
      raise exception 'Periode akuntansi tidak ditemukan.' using errcode = 'P0002';
    end if;
    if p_date not between v_period.start_date and v_period.end_date then
      raise exception 'Tanggal jurnal % di luar periode %..%.', p_date, v_period.start_date, v_period.end_date
        using errcode = 'P0002';
    end if;
  else
    select * into v_period from public.accounting_periods
    where p_date between start_date and end_date order by start_date desc limit 1;
    if not found then
      insert into public.accounting_periods (start_date, end_date, status)
      values (date_trunc('month', p_date)::date, (date_trunc('month', p_date) + interval '1 month - 1 day')::date, 'open')
      on conflict (start_date, end_date) do nothing;
      select * into v_period from public.accounting_periods
      where p_date between start_date and end_date order by start_date desc limit 1;
    end if;
  end if;
  if v_period.status = 'closed' then
    raise exception 'Tidak dapat posting ke periode tertutup (% s.d. %).', v_period.start_date, v_period.end_date
      using errcode = 'P0003';
  end if;
  return v_period.id;
end $$;

-- Posting jurnal seimbang (minimal 2 baris). Satu event per referensi.
create or replace function public.post_journal(p_header jsonb, p_lines jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_id uuid; v_number text; v_date date; v_description text;
  v_reference_type text; v_reference_id uuid; v_source_event text;
  v_period_id uuid; v_reversed_journal_id uuid; v_created_by uuid;
  v_debit numeric(14,2) := 0; v_credit numeric(14,2) := 0;
  v_account_id uuid; v_account_code text;
  v_line_debit numeric(14,2); v_line_credit numeric(14,2);
  v_line jsonb;
begin
  -- Fungsi ini SECURITY DEFINER.
  --  * pengguna login yang tidak terdaftar/aktif: ditolak
  --  * admin: hanya lewat jurnal otomatis (dipanggil dari trigger pembayaran/penyelesaian sesi);
  --    memanggil post_journal langsung (jurnal manual) hanya boleh owner
  --  * auth.uid() kosong = SQL Editor/migration oleh pemilik database
  if auth.uid() is not null then
    if not public.is_app_user() then
      raise exception 'Akun ini tidak terdaftar sebagai pengguna Kilas Studio.' using errcode = '42501';
    end if;
    if pg_trigger_depth() = 0 and not public.is_owner() then
      raise exception 'Jurnal manual hanya dapat diposting oleh owner.' using errcode = '42501';
    end if;
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' then
    raise exception 'p_lines harus array.' using errcode = 'P0004';
  end if;
  if jsonb_array_length(p_lines) < 2 then
    raise exception 'Jurnal minimal 2 baris.' using errcode = 'P0005';
  end if;

  v_date := coalesce(nullif(p_header->>'journal_date', '')::date, public.today_wib());
  v_description := coalesce(nullif(trim(p_header->>'description'), ''), 'Jurnal umum');
  v_reference_type := nullif(trim(p_header->>'reference_type'), '');
  v_reference_id := nullif(p_header->>'reference_id', '')::uuid;
  v_source_event := coalesce(nullif(trim(p_header->>'source_event'), ''), 'manual');
  v_period_id := nullif(p_header->>'period_id', '')::uuid;
  v_reversed_journal_id := nullif(p_header->>'reversed_journal_id', '')::uuid;
  v_created_by := coalesce(nullif(p_header->>'created_by', '')::uuid, auth.uid());

  if v_reference_id is not null and v_reference_type is null then
    raise exception 'reference_type wajib diisi jika reference_id diisi.' using errcode = 'P0004';
  end if;
  if v_reference_id is not null and exists (
       select 1 from public.photobooth_journals
       where reference_type = v_reference_type and reference_id = v_reference_id and source_event = v_source_event) then
    raise exception 'Event jurnal sudah diposting.' using errcode = 'P0006';
  end if;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    v_line_debit := coalesce(nullif(v_line->>'debit', '')::numeric(14,2), 0);
    v_line_credit := coalesce(nullif(v_line->>'credit', '')::numeric(14,2), 0);
    if v_line_debit < 0 or v_line_credit < 0
       or (v_line_debit > 0 and v_line_credit > 0)
       or (v_line_debit = 0 and v_line_credit = 0) then
      raise exception 'Baris debit/kredit tidak valid.' using errcode = 'P0007';
    end if;
    v_account_id := nullif(v_line->>'account_id', '')::uuid;
    v_account_code := nullif(trim(v_line->>'account_code'), '');
    if v_account_id is null and v_account_code is not null then
      select id into v_account_id from public.photobooth_accounts where code = v_account_code;
    end if;
    if v_account_id is null or not exists (select 1 from public.photobooth_accounts where id = v_account_id) then
      raise exception 'Akun tidak valid.' using errcode = 'P0008';
    end if;
    v_debit := v_debit + v_line_debit;
    v_credit := v_credit + v_line_credit;
  end loop;

  if v_debit <> v_credit then
    raise exception 'Jurnal tidak seimbang: debit=% kredit=%', v_debit, v_credit using errcode = 'P0009';
  end if;

  v_period_id := public.validate_journal_period(v_period_id, v_date);
  v_number := coalesce(nullif(trim(p_header->>'journal_number'), ''),
                       'JRN-' || to_char(v_date, 'YYYY') || '-' || lpad(nextval('public.photobooth_journal_sequence')::text, 5, '0'));

  insert into public.photobooth_journals
    (journal_number, journal_date, description, reference_type, reference_id, source_event,
     posted_at, created_by, reversed_journal_id, period_id, is_posted)
  values
    (v_number, v_date, v_description, v_reference_type, v_reference_id, v_source_event,
     now(), v_created_by, v_reversed_journal_id, v_period_id, true)
  returning id into v_id;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    v_account_id := nullif(v_line->>'account_id', '')::uuid;
    v_account_code := nullif(trim(v_line->>'account_code'), '');
    if v_account_id is null and v_account_code is not null then
      select id into v_account_id from public.photobooth_accounts where code = v_account_code;
    end if;
    insert into public.photobooth_journal_lines (journal_id, account_id, debit, credit, memo)
    values (v_id, v_account_id,
            coalesce(nullif(v_line->>'debit', '')::numeric(14,2), 0),
            coalesce(nullif(v_line->>'credit', '')::numeric(14,2), 0),
            nullif(trim(v_line->>'memo'), ''));
  end loop;
  return v_id;
end $$;

-- Reversal: referensinya adalah jurnal yang dibalik, sehingga satu referensi
-- bisa punya lebih dari satu reversal untuk jurnal yang berbeda.
create or replace function public.reverse_journal(p_journal_id uuid, p_reason text)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_source public.photobooth_journals%rowtype;
  v_lines jsonb := '[]'::jsonb;
  v_line record;
begin
  if not public.is_owner_or_system() then
    raise exception 'Reversal jurnal hanya dapat dilakukan owner.' using errcode = '42501';
  end if;
  select * into v_source from public.photobooth_journals where id = p_journal_id;
  if not found then raise exception 'Jurnal sumber tidak ada.' using errcode = 'P0010'; end if;
  if not v_source.is_posted then raise exception 'Jurnal belum posted.' using errcode = 'P0011'; end if;
  if v_source.source_event = 'reversal' then raise exception 'Jurnal reversal tidak dapat dibalik lagi.' using errcode = 'P0012'; end if;
  if exists (select 1 from public.photobooth_journals where reversed_journal_id = p_journal_id) then
    raise exception 'Jurnal sudah dibalik.' using errcode = 'P0012';
  end if;
  for v_line in select * from public.photobooth_journal_lines where journal_id = p_journal_id loop
    v_lines := v_lines || jsonb_build_object('account_id', v_line.account_id,
                                             'debit', v_line.credit, 'credit', v_line.debit,
                                             'memo', coalesce(nullif(trim(p_reason), ''), 'Reversal'));
  end loop;
  return public.post_journal(
    jsonb_build_object('journal_date', public.today_wib(),
                       'description', 'Reversal ' || v_source.journal_number || ': ' || coalesce(nullif(trim(p_reason), ''), v_source.description),
                       'reference_type', 'journal', 'reference_id', p_journal_id,
                       'source_event', 'reversal', 'reversed_journal_id', p_journal_id),
    v_lines);
end $$;

-- ===================== 6. Fungsi posting per event =====================

-- Helper: baris jurnal; mengembalikan array kosong jika nominal 0 (baris 0 ditolak post_journal).
create or replace function public.journal_line(p_account_code text, p_debit numeric, p_credit numeric, p_memo text default null)
returns jsonb language sql immutable set search_path = public as $$
  select case when coalesce(p_debit, 0) = 0 and coalesce(p_credit, 0) = 0 then '[]'::jsonb
              else jsonb_build_array(jsonb_build_object('account_code', p_account_code,
                     'debit', coalesce(p_debit, 0), 'credit', coalesce(p_credit, 0), 'memo', p_memo)) end
$$;

create or replace function public.payment_method_account_code(p_payment_method_id uuid)
returns text language plpgsql stable set search_path = public as $$
declare v_code text;
begin
  select a.code into v_code from public.payment_methods pm
  join public.photobooth_accounts a on a.id = pm.account_id
  where pm.id = p_payment_method_id and pm.active;
  if v_code is null then raise exception 'Metode pembayaran tidak valid.' using errcode = 'P0013'; end if;
  return v_code;
end $$;

create or replace function public.post_dp_received(p_reference_type text, p_reference_id uuid, p_amount numeric,
  p_payment_method_id uuid, p_description text default null, p_period_id uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
begin
  return public.post_journal(
    jsonb_build_object('journal_date', public.today_wib(), 'description', coalesce(p_description, 'Penerimaan DP'),
      'reference_type', p_reference_type, 'reference_id', p_reference_id, 'source_event', 'dp_received', 'period_id', p_period_id),
    public.journal_line(public.payment_method_account_code(p_payment_method_id), p_amount, 0)
    || public.journal_line('2101', 0, p_amount));
end $$;

-- Sesi studio selesai. Pendapatan dicatat bruto (sebelum diskon); diskon di-debit ke 4201.
-- Sebelumnya kredit pendapatan = total - pajak - diskon sehingga jurnal selisih 2x diskon.
create or replace function public.post_session_completed(p_reference_type text, p_reference_id uuid, p_total numeric,
  p_deferred numeric, p_received numeric, p_payment_method_id uuid default null, p_tax numeric default 0,
  p_discount numeric default 0, p_description text default null, p_period_id uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_receivable numeric(14,2);
  v_lines jsonb := '[]'::jsonb;
begin
  if p_received > 0 and p_payment_method_id is null then
    raise exception 'p_payment_method_id wajib jika p_received > 0.' using errcode = 'P0013';
  end if;
  v_receivable := greatest(p_total - coalesce(p_deferred, 0) - coalesce(p_received, 0), 0);
  v_lines := public.journal_line('2101', p_deferred, 0)
          || case when coalesce(p_received, 0) > 0
                  then public.journal_line(public.payment_method_account_code(p_payment_method_id), p_received, 0)
                  else '[]'::jsonb end
          || public.journal_line('1101', v_receivable, 0)
          || public.journal_line('4201', p_discount, 0)
          || public.journal_line('4001', 0, greatest(p_total - coalesce(p_tax, 0) + coalesce(p_discount, 0), 0))
          || public.journal_line('2102', 0, p_tax);
  return public.post_journal(
    jsonb_build_object('journal_date', public.today_wib(), 'description', coalesce(p_description, 'Sesi studio selesai'),
      'reference_type', p_reference_type, 'reference_id', p_reference_id, 'source_event', 'session_completed', 'period_id', p_period_id),
    v_lines);
end $$;

-- Pengakuan pendapatan photobooth berbasis kas (opsional; alur aplikasi memakai
-- pengakuan saat jasa selesai, lihat bagian 7). Baris bernilai 0 dilewati.
create or replace function public.post_photobooth_paid(p_reference_type text, p_reference_id uuid, p_base numeric,
  p_addon numeric, p_tax numeric, p_payment_method_id uuid, p_description text default null, p_period_id uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
begin
  return public.post_journal(
    jsonb_build_object('journal_date', public.today_wib(), 'description', coalesce(p_description, 'Pembayaran photobooth'),
      'reference_type', p_reference_type, 'reference_id', p_reference_id, 'source_event', 'photobooth_paid', 'period_id', p_period_id),
    public.journal_line(public.payment_method_account_code(p_payment_method_id),
                        coalesce(p_base, 0) + coalesce(p_addon, 0) + coalesce(p_tax, 0), 0)
    || public.journal_line('4101', 0, p_base)
    || public.journal_line('4102', 0, p_addon)
    || public.journal_line('2102', 0, p_tax));
end $$;

create or replace function public.post_cancel_forfeit(p_reference_type text, p_reference_id uuid, p_amount numeric,
  p_description text default null, p_period_id uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
begin
  return public.post_journal(
    jsonb_build_object('journal_date', public.today_wib(), 'description', coalesce(p_description, 'Pembatalan: dana hangus'),
      'reference_type', p_reference_type, 'reference_id', p_reference_id, 'source_event', 'cancel_forfeit', 'period_id', p_period_id),
    public.journal_line('2101', p_amount, 0) || public.journal_line('4901', 0, p_amount));
end $$;

create or replace function public.post_cancel_refund(p_reference_type text, p_reference_id uuid, p_amount numeric,
  p_payment_method_id uuid, p_description text default null, p_period_id uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
begin
  return public.post_journal(
    jsonb_build_object('journal_date', public.today_wib(), 'description', coalesce(p_description, 'Refund pembatalan'),
      'reference_type', p_reference_type, 'reference_id', p_reference_id, 'source_event', 'cancel_refund', 'period_id', p_period_id),
    public.journal_line('2101', p_amount, 0)
    || public.journal_line(public.payment_method_account_code(p_payment_method_id), 0, p_amount));
end $$;

create or replace function public.post_payment_fee(p_reference_type text, p_reference_id uuid, p_fee numeric,
  p_payment_method_id uuid, p_description text default null, p_period_id uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
begin
  return public.post_journal(
    jsonb_build_object('journal_date', public.today_wib(), 'description', coalesce(p_description, 'Fee pembayaran'),
      'reference_type', p_reference_type, 'reference_id', p_reference_id, 'source_event', 'payment_fee', 'period_id', p_period_id),
    public.journal_line('5201', p_fee, 0)
    || public.journal_line(public.payment_method_account_code(p_payment_method_id), 0, p_fee));
end $$;

-- ===================== 7. Otomatisasi photobooth =====================

alter table public.photobooth_payments add column if not exists payment_type public.payment_type;
alter table public.photobooth_payments add column if not exists payment_method_id uuid references public.payment_methods(id);
alter table public.photobooth_payments add column if not exists fee_amount numeric(14,2) not null default 0 check (fee_amount >= 0);
alter table public.photobooth_payments add column if not exists recorded_by text;
alter table public.photobooth_payments alter column payment_date set default public.today_wib();
-- Metode "card" (Kartu) ada di payment_methods, jadi juga harus diterima tabel pembayaran.
alter table public.photobooth_payments drop constraint if exists photobooth_payments_method_check;
alter table public.photobooth_payments add constraint photobooth_payments_method_check
  check (method in ('cash','transfer','qris','card','other'));

drop trigger if exists photobooth_payment_guard on public.photobooth_payments;
update public.photobooth_payments p set
  payment_type = coalesce(p.payment_type,
                          case when p.status = 'refunded' then 'refund'::public.payment_type
                               else 'full'::public.payment_type end),
  payment_method_id = coalesce(p.payment_method_id,
                               (select pm.id from public.payment_methods pm where pm.code = coalesce(p.method, 'cash')))
where p.payment_type is null or p.payment_method_id is null;
alter table public.photobooth_payments alter column payment_type set default 'full';
alter table public.photobooth_payments alter column payment_type set not null;

-- Validasi pembayaran sebelum disimpan.
create or replace function public.photobooth_payment_guard()
returns trigger language plpgsql set search_path = public as $$
declare v_trx public.photobooth_transactions%rowtype;
begin
  if tg_op = 'INSERT' then
    select * into v_trx from public.photobooth_transactions where id = new.transaction_id;
    if not found then raise exception 'Transaksi tidak ditemukan.' using errcode = 'P0002'; end if;
    if v_trx.service_status = 'Dibatalkan' then
      raise exception 'Transaksi sudah dibatalkan; pembayaran tidak dapat dicatat.' using errcode = 'P0001';
    end if;
    if new.status <> 'received' then
      raise exception 'Pembayaran baru harus berstatus received.' using errcode = 'P0001';
    end if;
    new.recorded_by := coalesce(lower(auth.jwt() ->> 'email'), new.recorded_by);
    if new.payment_date > public.today_wib() then
      raise exception 'Tanggal pembayaran tidak boleh di masa depan.' using errcode = 'P0001';
    end if;
    if new.payment_date < v_trx.transaction_date then
      raise exception 'Tanggal pembayaran tidak boleh sebelum tanggal transaksi (%).', v_trx.transaction_date using errcode = 'P0001';
    end if;
    select id, round(new.amount * fee_percent / 100, 2) into new.payment_method_id, new.fee_amount
    from public.payment_methods where code = new.method and active;
    if new.payment_method_id is null then
      raise exception 'Metode pembayaran % tidak aktif atau tidak dikenal.', new.method using errcode = 'P0013';
    end if;
    new.payment_type := case
      when v_trx.paid_amount = 0 and new.amount >= v_trx.total_amount then 'full'
      when new.amount >= v_trx.total_amount - v_trx.paid_amount then 'pelunasan'
      else 'dp' end;
    return new;
  elsif tg_op = 'UPDATE' then
    if new.amount is distinct from old.amount or new.method is distinct from old.method or new.fee_amount is distinct from old.fee_amount
       or new.transaction_id is distinct from old.transaction_id or new.payment_date is distinct from old.payment_date then
      raise exception 'Pembayaran yang sudah dijurnal tidak dapat diubah. Batalkan transaksi untuk refund.' using errcode = 'P0001';
    end if;
    if new.status is distinct from old.status
       and coalesce(current_setting('kilas.allow_cancel', true), '') <> 'on' then
      raise exception 'Status pembayaran hanya berubah melalui photobooth_cancel_transaction.' using errcode = 'P0001';
    end if;
    return new;
  else
    if exists (select 1 from public.photobooth_journals
               where reference_id = old.id and reference_type in ('payment', 'photobooth_payment')) then
      raise exception 'Pembayaran yang sudah dijurnal tidak dapat dihapus.' using errcode = 'P0001';
    end if;
    return old;
  end if;
end $$;
create trigger photobooth_payment_guard
before insert or update or delete on public.photobooth_payments
for each row execute function public.photobooth_payment_guard();

-- Sinkron paid_amount & payment_status. Variabel diberi awalan v_ karena nama
-- variabel yang sama dengan nama kolom membuat PL/pgSQL error "ambiguous".
drop trigger if exists photobooth_sync_transaction_payment_insert on public.photobooth_payments;
drop trigger if exists photobooth_sync_transaction_payment_update on public.photobooth_payments;
drop trigger if exists photobooth_sync_payment_totals on public.photobooth_payments;

create or replace function public.sync_photobooth_payment_totals()
returns trigger language plpgsql set search_path = public as $$
declare
  v_transaction_id uuid;
  v_received numeric(14,2);
  v_trx public.photobooth_transactions%rowtype;
  v_has_refund boolean;
begin
  v_transaction_id := case when tg_op = 'DELETE' then old.transaction_id else new.transaction_id end;
  select * into v_trx from public.photobooth_transactions where id = v_transaction_id for update;
  if not found then return null; end if;

  select coalesce(sum(p.amount) filter (where p.status = 'received'), 0),
         coalesce(bool_or(p.status = 'refunded'), false)
    into v_received, v_has_refund
  from public.photobooth_payments p where p.transaction_id = v_transaction_id;

  if v_received > v_trx.total_amount then
    raise exception 'Jumlah pembayaran melebihi total tagihan.' using errcode = 'P0014';
  end if;

  update public.photobooth_transactions set
    paid_amount = v_received,
    payment_status = case
      when v_trx.service_status = 'Dibatalkan' and v_has_refund and v_received = 0 then 'Dikembalikan'
      when v_received <= 0 then 'Belum Dibayar'
      when v_received < v_trx.total_amount then 'Dibayar Sebagian'
      else 'Lunas' end
  where id = v_transaction_id;
  return null;
end $$;
create trigger photobooth_sync_payment_totals
after insert or update or delete on public.photobooth_payments
for each row execute function public.sync_photobooth_payment_totals();

-- Jurnal penerimaan: Dr Kas/Bank/QRIS (neto setelah MDR) + Dr Beban MDR;
-- Cr Pendapatan Diterima di Muka (sesi belum dilaksanakan) atau Cr Piutang Usaha (sesi sudah selesai).
drop trigger if exists photobooth_record_payment_journal on public.photobooth_payments;
drop function if exists public.photobooth_record_payment_journal();
drop trigger if exists photobooth_post_payment_journal on public.photobooth_payments;

create or replace function public.photobooth_post_payment_journal()
returns trigger language plpgsql set search_path = public as $$
declare
  v_trx public.photobooth_transactions%rowtype;
begin
  select * into v_trx from public.photobooth_transactions where id = new.transaction_id;
  perform public.post_journal(
    jsonb_build_object('journal_date', new.payment_date,
                       'description', 'Penerimaan pembayaran ' || new.payment_number || ' (' || v_trx.transaction_number || ')',
                       'reference_type', 'photobooth_payment', 'reference_id', new.id,
                       'source_event', 'payment_received'),
    public.journal_line(public.payment_method_account_code(new.payment_method_id), new.amount - new.fee_amount, 0)
    || public.journal_line('5201', new.fee_amount, 0)
    || public.journal_line(case when v_trx.service_status = 'Selesai' then '1101' else '2101' end, 0, new.amount));
  return null;
end $$;
create trigger photobooth_post_payment_journal
after insert on public.photobooth_payments
for each row execute function public.photobooth_post_payment_journal();

-- Pengakuan pendapatan saat jasa selesai (insert langsung "Selesai" atau update ke "Selesai"):
--   Dr Pendapatan Diterima di Muka (yang sudah dibayar)
--   Dr Piutang Usaha (sisa)
--   Dr Diskon Penjualan
--       Cr Pendapatan Sewa Studio (harga sewa bruto)
--       Cr Utang Pajak (PPN keluaran, jika app_settings.tax_rate > 0)
drop trigger if exists photobooth_recognize_service_revenue on public.photobooth_transactions;
drop function if exists public.photobooth_recognize_service_revenue();
drop trigger if exists photobooth_recognize_revenue on public.photobooth_transactions;

create or replace function public.photobooth_recognize_revenue()
returns trigger language plpgsql set search_path = public as $$
declare
  v_deferred numeric(14,2);
  v_receivable numeric(14,2);
  v_net numeric(14,2);
  v_discount numeric(14,2);
  v_revenue_account text;
begin
  if new.service_status <> 'Selesai' or (tg_op = 'UPDATE' and old.service_status = 'Selesai') then
    return null;
  end if;
  if exists (select 1 from public.photobooth_journals
             where reference_id = new.id
               and ((reference_type = 'photobooth_transaction' and source_event = 'service_completed')
                    or reference_type = 'service_completion')) then
    return null;
  end if;

  v_deferred := least(new.paid_amount, new.total_amount);
  v_receivable := greatest(new.total_amount - new.paid_amount, 0);
  v_net := new.total_amount - new.tax_amount;
  v_discount := greatest(new.package_price - v_net, 0);
  -- Paket yang terhubung ke ruang studio = Pendapatan Sewa Studio; selain itu = Jasa Photobooth.
  select case when room_id is not null then '4001' else '4101' end into v_revenue_account
  from public.photobooth_packages where id = new.package_id;

  perform public.post_journal(
    jsonb_build_object('journal_date', coalesce(new.event_date, new.transaction_date),
                       'description', 'Pengakuan pendapatan jasa ' || new.transaction_number,
                       'reference_type', 'photobooth_transaction', 'reference_id', new.id,
                       'source_event', 'service_completed'),
    public.journal_line('2101', v_deferred, 0)
    || public.journal_line('1101', v_receivable, 0)
    || public.journal_line('4201', v_discount, 0)
    || public.journal_line(coalesce(v_revenue_account, '4001'), 0, v_net + v_discount)
    || public.journal_line('2102', 0, new.tax_amount));

  update public.photobooth_transactions set revenue_recognized = v_net where id = new.id;
  return null;
end $$;
create trigger photobooth_recognize_revenue
after insert or update of service_status on public.photobooth_transactions
for each row execute function public.photobooth_recognize_revenue();

-- Pembatalan transaksi yang belum selesai.
--   p_settlement = 'refund' : semua pembayaran dikembalikan (Dr 2101 / Cr Kas/Bank/QRIS)
--   p_settlement = 'forfeit': uang muka hangus menjadi pendapatan pembatalan (Dr 2101 / Cr 4901)
create or replace function public.photobooth_cancel_transaction(p_transaction_id uuid, p_reason text,
  p_settlement text default 'refund')
returns void language plpgsql set search_path = public as $$
declare
  v_trx public.photobooth_transactions%rowtype;
  v_payment record;
  v_received numeric(14,2);
begin
  if not public.is_owner_or_system() then
    raise exception 'Pembatalan hanya dapat dilakukan owner. Admin dapat mengajukan pembatalan.' using errcode = '42501';
  end if;
  if p_settlement not in ('refund', 'forfeit') then
    raise exception 'p_settlement harus refund atau forfeit.' using errcode = 'P0001';
  end if;
  if nullif(trim(p_reason), '') is null then
    raise exception 'Alasan pembatalan wajib diisi.' using errcode = 'P0001';
  end if;
  select * into v_trx from public.photobooth_transactions where id = p_transaction_id for update;
  if not found then raise exception 'Transaksi tidak ditemukan.' using errcode = 'P0002'; end if;
  if v_trx.service_status = 'Selesai' then
    raise exception 'Transaksi yang sudah selesai tidak dapat dibatalkan; gunakan reversal jurnal.' using errcode = 'P0001';
  end if;
  if v_trx.service_status = 'Dibatalkan' then
    raise exception 'Transaksi sudah dibatalkan.' using errcode = 'P0001';
  end if;

  perform set_config('kilas.allow_cancel', 'on', true);

  select coalesce(sum(amount), 0) into v_received
  from public.photobooth_payments where transaction_id = p_transaction_id and status = 'received';

  if v_received > 0 and p_settlement = 'refund' then
    for v_payment in
      select * from public.photobooth_payments
      where transaction_id = p_transaction_id and status = 'received' order by payment_date, created_at
    loop
      perform public.post_cancel_refund('photobooth_payment', v_payment.id, v_payment.amount, v_payment.payment_method_id,
                                        'Refund ' || v_payment.payment_number || ' (' || v_trx.transaction_number || ')');
      update public.photobooth_payments set status = 'refunded' where id = v_payment.id;
    end loop;
  elsif v_received > 0 then
    perform public.post_cancel_forfeit('photobooth_transaction', p_transaction_id, v_received,
                                       'Pembatalan ' || v_trx.transaction_number || ': uang muka hangus');
  end if;

  update public.photobooth_transactions set
    service_status = 'Dibatalkan',
    cancellation_reason = trim(p_reason),
    payment_status = case when v_received > 0 and p_settlement = 'refund' then 'Dikembalikan' else payment_status end
  where id = p_transaction_id;

  perform set_config('kilas.allow_cancel', 'off', true);
end $$;

-- ===================== 7b. Pengajuan admin -> persetujuan owner =====================

create or replace function public.guard_approval_request()
returns trigger language plpgsql set search_path = public as $$
declare v_trx public.photobooth_transactions%rowtype;
begin
  if tg_op = 'INSERT' then
    new.requested_by := coalesce(lower(auth.jwt() ->> 'email'), new.requested_by);
    new.status := 'pending';
    new.requested_at := now();
    new.decided_by := null; new.decided_at := null; new.decision_note := null;
    select * into v_trx from public.photobooth_transactions where id = new.transaction_id;
    if not found then raise exception 'Transaksi tidak ditemukan.' using errcode = 'P0002'; end if;
    if new.kind = 'cancel' and v_trx.service_status <> 'Menunggu Pelaksanaan' then
      raise exception 'Hanya sesi yang belum berlangsung yang dapat diajukan pembatalan.' using errcode = 'P0001';
    end if;
    return new;
  end if;
  -- UPDATE hanya lewat decide_approval_request (owner).
  if coalesce(current_setting('kilas.deciding', true), '') <> 'on' then
    raise exception 'Pengajuan hanya dapat diputuskan melalui fungsi decide_approval_request.' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists approval_requests_guard on public.approval_requests;
create trigger approval_requests_guard
before insert or update on public.approval_requests
for each row execute function public.guard_approval_request();

-- Owner menyetujui/menolak pengajuan. Pembatalan yang disetujui langsung dijalankan
-- (refund atau DP hangus beserta jurnalnya). Koreksi yang disetujui berarti owner sudah
-- menindaklanjuti (mis. reversal jurnal atau pembatalan) dan dicatat sebagai selesai.
create or replace function public.decide_approval_request(p_request_id uuid, p_approve boolean, p_note text default null)
returns void language plpgsql set search_path = public as $$
declare v_req public.approval_requests%rowtype;
begin
  if not public.is_owner_or_system() then
    raise exception 'Hanya owner yang dapat memutuskan pengajuan.' using errcode = '42501';
  end if;
  select * into v_req from public.approval_requests where id = p_request_id for update;
  if not found then raise exception 'Pengajuan tidak ditemukan.' using errcode = 'P0002'; end if;
  if v_req.status <> 'pending' then raise exception 'Pengajuan sudah diputuskan.' using errcode = 'P0001'; end if;
  if not p_approve and nullif(trim(p_note), '') is null then
    raise exception 'Alasan penolakan wajib diisi.' using errcode = 'P0001';
  end if;

  if p_approve and v_req.kind = 'cancel' then
    perform public.photobooth_cancel_transaction(v_req.transaction_id, v_req.reason, v_req.settlement);
  end if;

  perform set_config('kilas.deciding', 'on', true);
  update public.approval_requests
  set status = case when p_approve then 'approved' else 'rejected' end,
      decided_by = coalesce(lower(auth.jwt() ->> 'email'), 'system'),
      decided_at = now(),
      decision_note = nullif(trim(p_note), '')
  where id = p_request_id;
  perform set_config('kilas.deciding', 'off', true);
end $$;

-- ===================== 8. Reservasi lama & pendapatan dari jurnal =====================

create or replace function public.sync_reservation_payment_totals()
returns trigger language plpgsql set search_path = public as $$
declare
  v_reservation_id uuid;
  v_received numeric(14,2);
  v_total numeric(14,2);
  v_status text;
begin
  v_reservation_id := case when tg_op = 'DELETE' then old.reservation_id else new.reservation_id end;
  if v_reservation_id is null then return null; end if;
  select r.total_amount, r.status into v_total, v_status from public.reservations r where r.id = v_reservation_id;
  if not found then return null; end if;
  select coalesce(sum(p.amount) filter (where p.status = 'paid'), 0) into v_received
  from public.payments p where p.reservation_id = v_reservation_id;
  if v_received > v_total then
    raise exception 'Pembayaran reservasi melebihi total.' using errcode = 'P0015';
  end if;
  update public.reservations set
    paid_amount = v_received,
    payment_status = case
      when v_status = 'cancelled' and v_received = 0
           and exists (select 1 from public.payments p where p.reservation_id = v_reservation_id and p.status = 'refunded')
        then 'Dikembalikan'
      when v_received <= 0 then 'Belum Dibayar'
      when v_received < v_total then 'Dibayar Sebagian'
      else 'Lunas' end
  where id = v_reservation_id;
  return null;
end $$;
drop trigger if exists reservations_sync_payment_totals on public.payments;
create trigger reservations_sync_payment_totals
after insert or update or delete on public.payments
for each row execute function public.sync_reservation_payment_totals();

-- revenue_recognized diperbarui dari jurnal yang diposting lewat fungsi event.
-- (Sebelumnya fungsi & trigger ini tertulis dua kali.)
create or replace function public.sync_revenue_from_posted_journal()
returns trigger language plpgsql set search_path = public as $$
declare
  v_journal public.photobooth_journals%rowtype;
  v_revenue numeric(14,2);
begin
  select * into v_journal from public.photobooth_journals
  where id = case when tg_op = 'DELETE' then old.journal_id else new.journal_id end;
  if not found then return null; end if;

  if v_journal.source_event = 'session_completed' and v_journal.reference_type = 'reservation' then
    select coalesce(sum(l.credit - l.debit), 0) into v_revenue
    from public.photobooth_journal_lines l
    join public.photobooth_accounts a on a.id = l.account_id
    where l.journal_id = v_journal.id and a.code in ('4001', '4201');
    update public.reservations set revenue_recognized = greatest(v_revenue, 0), status = 'completed'
    where id = v_journal.reference_id;
  elsif v_journal.source_event = 'photobooth_paid' and v_journal.reference_type = 'photobooth_transaction' then
    select coalesce(sum(l.credit - l.debit), 0) into v_revenue
    from public.photobooth_journal_lines l
    join public.photobooth_accounts a on a.id = l.account_id
    where l.journal_id = v_journal.id and a.code in ('4101', '4102');
    update public.photobooth_transactions set revenue_recognized = greatest(v_revenue, 0)
    where id = v_journal.reference_id;
  end if;
  return null;
end $$;
drop trigger if exists sync_revenue_from_posted_journal on public.photobooth_journal_lines;
create trigger sync_revenue_from_posted_journal
after insert on public.photobooth_journal_lines
for each row execute function public.sync_revenue_from_posted_journal();

-- ===================== 9. RLS, grant, EXECUTE =====================

alter table public.accounting_periods enable row level security;
alter table public.payment_methods enable row level security;
alter table public.photobooth_accounts enable row level security;
alter table public.photobooth_journals enable row level security;
alter table public.photobooth_journal_lines enable row level security;

-- Semua policy (termasuk tabel baru dari migration ini) dipasang ulang: hanya admin terdaftar.
select public.kilas_apply_admin_policies();

revoke insert, update, delete on public.photobooth_journals, public.photobooth_journal_lines from anon, authenticated;
grant select on public.photobooth_journals, public.photobooth_journal_lines to authenticated;
grant select, insert, update on public.accounting_periods to authenticated;
grant select, insert, update, delete on public.payment_methods to authenticated;
revoke all on public.accounting_periods, public.payment_methods from anon;

-- Supabase memberi EXECUTE ke PUBLIC/anon secara default. Fungsi SECURITY DEFINER
-- di bawah dapat menulis jurnal, jadi pengguna yang belum login tidak boleh memanggilnya.
do $$
declare v_fn text;
begin
  foreach v_fn in array array[
    'public.validate_journal_period(uuid,date)',
    'public.post_journal(jsonb,jsonb)',
    'public.reverse_journal(uuid,text)',
    'public.post_dp_received(text,uuid,numeric,uuid,text,uuid)',
    'public.post_session_completed(text,uuid,numeric,numeric,numeric,uuid,numeric,numeric,text,uuid)',
    'public.post_photobooth_paid(text,uuid,numeric,numeric,numeric,uuid,text,uuid)',
    'public.post_cancel_forfeit(text,uuid,numeric,text,uuid)',
    'public.post_cancel_refund(text,uuid,numeric,uuid,text,uuid)',
    'public.post_payment_fee(text,uuid,numeric,uuid,text,uuid)',
    'public.photobooth_cancel_transaction(uuid,text,text)',
    'public.decide_approval_request(uuid,boolean,text)',
    'public.payment_method_account_code(uuid)',
    'public.journal_line(text,numeric,numeric,text)'
  ] loop
    execute format('revoke execute on function %s from public, anon', v_fn);
    execute format('grant execute on function %s to authenticated', v_fn);
  end loop;
end $$;

-- ===================== 10. Bersihkan trigger sisa versi lama =====================
-- Database yang pernah memakai versi project sebelumnya bisa menyimpan trigger lama
-- (mis. penghitung pajak 11% tetap) yang berjalan setelah trigger sistem ini dan
-- menimpa hasilnya. Semua trigger di luar daftar resmi berikut dihapus; daftarnya
-- ditampilkan sebagai NOTICE.
do $$
declare
  v_allowed jsonb := jsonb_build_object(
    'photobooth_transactions', jsonb_build_array('photobooth_set_transaction_number', 'photobooth_set_tax', 'photobooth_recognize_revenue'),
    'photobooth_payments', jsonb_build_array('photobooth_set_payment_number', 'photobooth_payment_guard', 'photobooth_sync_payment_totals', 'photobooth_post_payment_journal'),
    'photobooth_journals', jsonb_build_array('photobooth_set_journal_number', 'protect_posted_journal'),
    'photobooth_journal_lines', jsonb_build_array('protect_posted_journal_line', 'sync_revenue_from_posted_journal'),
    'photobooth_transaction_addons', jsonb_build_array(),
    'photobooth_packages', jsonb_build_array(),
    'photobooth_accounts', jsonb_build_array(),
    'payment_methods', jsonb_build_array(),
    'discount_rules', jsonb_build_array(),
    'app_settings', jsonb_build_array(),
    'app_users', jsonb_build_array('app_users_guard'),
    'approval_requests', jsonb_build_array('approval_requests_guard'),
    'customers', jsonb_build_array(),
    'studio_rooms', jsonb_build_array('studio_rooms_sync_package'),
    'reservations', jsonb_build_array('reservations_set_ends_at', 'reservations_create_payment', 'reservations_guard_paid_price',
                                      'reservations_sync_payment', 'reservations_set_tax'),
    'payments', jsonb_build_array('reservations_sync_payment_totals')
  );
  v_table text;
  v_trigger record;
begin
  for v_table in select jsonb_object_keys(v_allowed) loop
    continue when to_regclass('public.' || v_table) is null;
    for v_trigger in
      select t.tgname from pg_trigger t
      where t.tgrelid = ('public.' || v_table)::regclass and not t.tgisinternal
        and not (v_allowed -> v_table) ? t.tgname
    loop
      execute format('drop trigger %I on public.%I', v_trigger.tgname, v_table);
      raise notice 'Trigger lama dihapus: %.%', v_table, v_trigger.tgname;
    end loop;
  end loop;
end $$;

