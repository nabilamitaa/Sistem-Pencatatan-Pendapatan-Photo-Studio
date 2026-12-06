-- Skema database Kilas Studio: pencatatan pendapatan sewa ruang foto studio.
-- Langkah 1 dari 2 (langkah 2: supabase/migrations/202612060004_repair_accounting_sql.sql).
-- Aman dijalankan ulang (idempotent) di Supabase SQL Editor.
-- Zona waktu bisnis: Asia/Jakarta (WIB).
-- Catatan: menjalankan ulang seed ruangan akan mengembalikan nama, tarif, dan kapasitas ROOM-01..03.

create extension if not exists pgcrypto;
create extension if not exists btree_gist;

-- ===================== Admin & pengaturan =====================

-- Pengguna aplikasi dan perannya.
--   owner : pemilik usaha (tepat satu orang) - laporan, akuntansi, tarif, pajak, promo,
--           persetujuan pembatalan/koreksi, kelola pengguna.
--   admin : staf studio - booking, pembayaran, tandai sesi selesai, pelanggan, mengajukan
--           pembatalan/koreksi. Diskon hanya lewat promo resmi yang dibuat owner.
-- Akun login dibuat di Supabase Authentication; emailnya didaftarkan di tabel ini.
-- Owner pertama (sekali saja, di SQL Editor):
--   insert into public.app_users (email, full_name, role) values ('owner@domain.com', 'Nama Owner', 'owner');
create table if not exists public.app_users (
    email text primary key check (email = lower(trim(email)) and position('@' in email) > 1),
    full_name text not null default '',
    role text not null default 'admin' check (role in ('owner', 'admin')),
    active boolean not null default true,
    created_at timestamptz not null default now()
);
-- Hanya boleh ada satu owner.
create unique index if not exists app_users_single_owner on public.app_users ((role)) where role = 'owner';

-- Pindahkan pengguna dari versi sebelumnya (tabel app_admins): yang terdaftar paling awal menjadi owner.
do $$
begin
    if to_regclass('public.app_admins') is not null then
        insert into public.app_users (email, role, created_at)
        select email,
               case when row_number() over (order by created_at, email) = 1
                         and not exists (select 1 from public.app_users where role = 'owner')
                    then 'owner' else 'admin' end,
               created_at
        from public.app_admins
        on conflict (email) do nothing;
        drop table public.app_admins;
    end if;
end;
$$;

create or replace function public.current_app_role()
returns text
language sql
stable
security definer
set search_path = public
as $$
    select role from public.app_users
    where email = lower(coalesce(auth.jwt() ->> 'email', '')) and active;
$$;

create or replace function public.is_app_user()
returns boolean language sql stable security definer set search_path = public
as $$ select public.current_app_role() is not null $$;

create or replace function public.is_owner()
returns boolean language sql stable security definer set search_path = public
as $$ select coalesce(public.current_app_role() = 'owner', false) $$;

-- Nama tampilan semua pengguna (untuk keterangan "dicatat oleh"). Hanya email, nama, dan peran;
-- admin tetap tidak dapat mengelola atau melihat status pengguna lain.
create or replace function public.list_user_names()
returns table (email text, full_name text, role text)
language sql
stable
security definer
set search_path = public
as $$
    select u.email, u.full_name, u.role from public.app_users u where public.is_app_user();
$$;

-- Dipertahankan agar kompatibel dengan versi sebelumnya: true untuk semua pengguna aktif.
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public
as $$ select public.is_app_user() $$;

-- Owner (dari aplikasi) atau pemilik database (SQL Editor/migration, tanpa sesi login).
create or replace function public.is_owner_or_system()
returns boolean language sql stable security definer set search_path = public
as $$ select auth.uid() is null or public.is_owner() $$;

create or replace function public.guard_app_users()
returns trigger
language plpgsql
set search_path = public
as $$
declare v_me text := lower(coalesce(auth.jwt() ->> 'email', ''));
begin
    if tg_op = 'DELETE' then
        if old.role = 'owner' then
            raise exception 'Owner tidak dapat dihapus.' using errcode = 'P0001';
        end if;
        return old;
    end if;
    if tg_op = 'UPDATE' and old.email = v_me and (new.active is distinct from old.active or new.role is distinct from old.role) then
        raise exception 'Anda tidak dapat menonaktifkan atau mengubah peran akun sendiri.' using errcode = 'P0001';
    end if;
    if tg_op = 'UPDATE' and new.email is distinct from old.email then
        raise exception 'Email pengguna tidak dapat diubah; nonaktifkan lalu tambahkan email baru.' using errcode = 'P0001';
    end if;
    if new.role = 'owner' and not new.active then
        raise exception 'Owner harus selalu aktif.' using errcode = 'P0001';
    end if;
    return new;
end;
$$;

drop trigger if exists app_users_guard on public.app_users;
create trigger app_users_guard
before insert or update or delete on public.app_users
for each row execute function public.guard_app_users();

-- Tanggal hari ini menurut WIB. Server Supabase memakai UTC, sehingga current_date
-- antara pukul 00.00-07.00 WIB masih menunjuk ke hari sebelumnya.
create or replace function public.today_wib()
returns date
language sql
stable
set search_path = public
as $$ select (now() at time zone 'Asia/Jakarta')::date $$;

-- Pengaturan usaha (satu baris).
-- tax_rate = tarif efektif PPN. PKP: 0.11 (12% x DPP 11/12, PMK 131/2024).
-- Bukan PKP (omzet <= Rp4,8 miliar/tahun): 0 -> tidak memungut PPN.
create table if not exists public.app_settings (
    id boolean primary key default true check (id),
    business_name text not null default 'Kilas Studio',
    tax_rate numeric(6, 4) not null default 0.11 check (tax_rate >= 0 and tax_rate < 1),
    tax_label text not null default 'PPN 11% (12% x DPP 11/12)',
    updated_at timestamptz not null default now()
);
insert into public.app_settings (id) values (true) on conflict (id) do nothing;

-- Profil usaha untuk kop invoice & kuitansi, cara pembayaran, dan kebijakan. Nilai awal adalah
-- CONTOH FIKTIF; owner menggantinya di aplikasi (Master Data > Profil & invoice).
alter table public.app_settings add column if not exists business_address text not null default 'Jl. Contoh Kreatif No. 27, Kebayoran Baru, Jakarta Selatan 12110';
alter table public.app_settings add column if not exists business_phone text not null default '0812-0000-2701';
alter table public.app_settings add column if not exists business_email text not null default 'halo@kilasstudio.example';
alter table public.app_settings add column if not exists business_city text not null default 'Jakarta';
alter table public.app_settings add column if not exists npwp text;
alter table public.app_settings add column if not exists bank_name text not null default 'Bank Contoh';
alter table public.app_settings add column if not exists bank_account_no text not null default '000-000-0000';
alter table public.app_settings add column if not exists bank_account_name text not null default 'Kilas Studio';
alter table public.app_settings add column if not exists qris_note text not null default 'QRIS tersedia di meja resepsionis dan dapat dikirim melalui WhatsApp.';
alter table public.app_settings add column if not exists dp_percent numeric(5, 2) not null default 50 check (dp_percent between 0 and 100);
alter table public.app_settings add column if not exists payment_terms text not null default 'DP minimal 50% saat booking untuk mengunci jadwal. Pelunasan paling lambat saat sesi dimulai.';
alter table public.app_settings add column if not exists cancel_policy text not null default 'Pembatalan H-2 atau lebih sebelum sesi: DP dikembalikan penuh. Pembatalan kurang dari H-2: DP hangus.';

-- ===================== Tabel =====================

create table if not exists public.customers (
    id uuid primary key default gen_random_uuid(),
    full_name text not null check (char_length(trim(full_name)) >= 2),
    phone text not null unique,
    created_at timestamptz not null default now()
);

create table if not exists public.studio_rooms (
    id uuid primary key default gen_random_uuid(),
    code text not null unique,
    name text not null unique,
    hourly_rate numeric(12, 2) not null check (hourly_rate > 0),
    capacity smallint not null default 4 check (capacity > 0),
    active boolean not null default true,
    created_at timestamptz not null default now()
);

create table if not exists public.reservations (
    id uuid primary key default gen_random_uuid(),
    customer_id uuid not null references public.customers(id),
    room_id uuid not null references public.studio_rooms(id),
    starts_at timestamptz not null,
    duration_minutes integer not null check (duration_minutes between 30 and 240 and duration_minutes % 30 = 0),
    ends_at timestamptz not null,
    total_price numeric(12, 2) not null check (total_price > 0),
    status text not null default 'confirmed' check (status in ('confirmed', 'completed', 'cancelled')),
    notes text not null default '',
    created_at timestamptz not null default now(),
    constraint reservations_no_room_overlap
        exclude using gist (
            room_id with =,
            tstzrange(starts_at, ends_at, '[)') with &&
        ) where (status <> 'cancelled')
);

create table if not exists public.payments (
    id uuid primary key default gen_random_uuid(),
    reservation_id uuid not null unique references public.reservations(id) on delete cascade,
    amount numeric(12, 2) not null check (amount > 0),
    status text not null default 'pending' check (status in ('pending', 'paid', 'refunded')),
    method text check (method in ('cash', 'qris', 'transfer', 'card')),
    paid_at timestamptz,
    created_at timestamptz not null default now()
);

-- ===================== Indeks =====================

create index if not exists reservations_starts_at_idx on public.reservations (starts_at desc);
create index if not exists reservations_room_id_idx on public.reservations (room_id);
create index if not exists reservations_customer_id_idx on public.reservations (customer_id);
create index if not exists payments_status_idx on public.payments (status);

-- ===================== Trigger =====================

-- 1) Hitung waktu selesai sesi di database.
create or replace function public.set_reservation_ends_at()
returns trigger
language plpgsql
set search_path = public
as $$
begin
    new.ends_at := new.starts_at + new.duration_minutes * interval '1 minute';
    return new;
end;
$$;

drop trigger if exists reservations_set_ends_at on public.reservations;
create trigger reservations_set_ends_at
before insert or update on public.reservations
for each row execute function public.set_reservation_ends_at();

-- 2) Buat tagihan "pending" setiap kali reservasi baru dibuat.
create or replace function public.create_reservation_payment()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
    insert into public.payments (reservation_id, amount)
    values (new.id, new.total_price);
    return new;
end;
$$;

drop trigger if exists reservations_create_payment on public.reservations;
create trigger reservations_create_payment
after insert on public.reservations
for each row execute function public.create_reservation_payment();

-- 3) Jaga harga reservasi yang sudah lunas.
--    Kas yang sudah diterima tidak boleh berubah diam-diam; batalkan lalu buat reservasi baru.
create or replace function public.guard_paid_reservation_price()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
    if new.total_price is distinct from old.total_price
       and exists (
           select 1 from public.payments
           where reservation_id = new.id and status = 'paid'
       ) then
        raise exception 'Reservasi ini sudah lunas, sehingga harganya tidak dapat diubah. Batalkan lalu buat reservasi baru.'
            using errcode = 'P0001';
    end if;
    return new;
end;
$$;

drop trigger if exists reservations_guard_paid_price on public.reservations;
create trigger reservations_guard_paid_price
before update of total_price on public.reservations
for each row execute function public.guard_paid_reservation_price();

-- 4) Sinkronkan pembayaran ketika reservasi diubah:
--    - harga berubah  -> jumlah tagihan "pending" ikut diperbarui
--    - dibatalkan     -> pembayaran "paid" dicatat sebagai "refunded"
create or replace function public.sync_payment_with_reservation()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
    if new.total_price is distinct from old.total_price then
        update public.payments
        set amount = new.total_price
        where reservation_id = new.id and status = 'pending';
    end if;

    if new.status = 'cancelled' and old.status is distinct from 'cancelled' then
        update public.payments
        set status = 'refunded'
        where reservation_id = new.id and status = 'paid';
    end if;

    return new;
end;
$$;

drop trigger if exists reservations_sync_payment on public.reservations;
create trigger reservations_sync_payment
after update on public.reservations
for each row execute function public.sync_payment_with_reservation();

-- ===================== Data awal ruangan =====================

insert into public.studio_rooms (code, name, hourly_rate, capacity)
values
    ('ROOM-01', 'Ruang Classic', 300000, 5),
    ('ROOM-02', 'Ruang Bloom', 500000, 10),
    ('ROOM-03', 'Ruang Noir', 1200000, 30)
on conflict (code) do update
set name = excluded.name,
    hourly_rate = excluded.hourly_rate,
    capacity = excluded.capacity;

-- ===================== Row Level Security =====================

alter table public.customers enable row level security;
alter table public.studio_rooms enable row level security;
alter table public.reservations enable row level security;
alter table public.payments enable row level security;

-- Policy dipasang oleh public.kilas_apply_admin_policies() di bagian akhir file ini.

-- ===================== Sistem Pendapatan Photobooth =====================
-- Tabel reservasi di atas dipertahankan untuk data historis; aplikasi pendapatan
-- (frontend/revenue-app.js) memakai tabel photobooth_* di bawah ini.
--
-- PENTING: setelah file ini, jalankan juga
--   supabase/migrations/202612060004_repair_accounting_sql.sql
-- Migration tersebut memasang pajak, sinkronisasi pembayaran, jurnal otomatis,
-- pembatalan/refund, periode akuntansi, dan pembatasan hak akses jurnal.

create table if not exists public.photobooth_packages (
    id uuid primary key default gen_random_uuid(),
    code text not null unique,
    name text not null,
    description text not null default '',
    duration_minutes integer not null check (duration_minutes > 0),
    facilities text not null default '',
    price numeric(14, 2) not null check (price >= 0),
    active boolean not null default true,
    created_at timestamptz not null default now()
);

create table if not exists public.photobooth_addons (
    id uuid primary key default gen_random_uuid(),
    code text not null unique,
    name text not null,
    description text not null default '',
    price numeric(14, 2) not null check (price >= 0),
    active boolean not null default true,
    created_at timestamptz not null default now()
);

alter table public.customers add column if not exists address text not null default '';

create table if not exists public.photobooth_accounts (
    id uuid primary key default gen_random_uuid(),
    code text not null unique,
    name text not null,
    type text not null check (type in ('asset','liability','equity','revenue','expense')),
    normal_balance text not null check (normal_balance in ('debit','credit')),
    active boolean not null default true,
    created_at timestamptz not null default now()
);

create table if not exists public.photobooth_transactions (
    id uuid primary key default gen_random_uuid(),
    transaction_number text not null unique,
    transaction_date date not null default current_date,
    event_date date,
    event_type text not null,
    location text not null default 'Studio Kilas',
    customer_id uuid not null references public.customers(id),
    package_id uuid not null references public.photobooth_packages(id),
    duration_minutes integer not null check (duration_minutes > 0),
    package_price numeric(14, 2) not null check (package_price >= 0),
    discount numeric(14, 2) not null default 0 check (discount >= 0),
    total_amount numeric(14, 2) not null check (total_amount >= 0),
    paid_amount numeric(14, 2) not null default 0 check (paid_amount >= 0),
    receivable_amount numeric(14, 2) generated always as (
        case when service_status = 'Dibatalkan' then 0
             else greatest(total_amount - paid_amount, 0) end
    ) stored,
    payment_status text not null default 'Belum Dibayar'
        check (payment_status in ('Belum Dibayar','Dibayar Sebagian','Lunas','Dikembalikan')),
    service_status text not null default 'Menunggu Pelaksanaan'
        check (service_status in ('Menunggu Pelaksanaan','Selesai','Dibatalkan')),
    revenue_recognized numeric(14, 2) not null default 0 check (revenue_recognized >= 0),
    cancellation_reason text,
    notes text not null default '',
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now()
);

create table if not exists public.photobooth_transaction_addons (
    id uuid primary key default gen_random_uuid(),
    transaction_id uuid not null references public.photobooth_transactions(id) on delete cascade,
    addon_id uuid not null references public.photobooth_addons(id),
    quantity integer not null default 1 check (quantity > 0),
    unit_price numeric(14, 2) not null check (unit_price >= 0),
    created_at timestamptz not null default now()
);

create table if not exists public.photobooth_payments (
    id uuid primary key default gen_random_uuid(),
    payment_number text not null unique,
    transaction_id uuid not null references public.photobooth_transactions(id),
    payment_date date not null default current_date,
    amount numeric(14, 2) not null check (amount > 0),
    method text not null check (method in ('cash','transfer','qris','other')),
    proof_url text,
    notes text not null default '',
    status text not null default 'received' check (status in ('received','refunded')),
    created_at timestamptz not null default now()
);

create table if not exists public.photobooth_journals (
    id uuid primary key default gen_random_uuid(),
    journal_number text not null unique,
    journal_date date not null default current_date,
    description text not null,
    reference_type text,
    reference_id uuid,
    is_posted boolean not null default true,
    created_at timestamptz not null default now()
);

create table if not exists public.photobooth_journal_lines (
    id uuid primary key default gen_random_uuid(),
    journal_id uuid not null references public.photobooth_journals(id) on delete cascade,
    account_id uuid not null references public.photobooth_accounts(id),
    debit numeric(14, 2) not null default 0 check (debit >= 0),
    credit numeric(14, 2) not null default 0 check (credit >= 0),
    constraint journal_line_debit_or_credit check ((debit > 0 and credit = 0) or (credit > 0 and debit = 0))
);

create index if not exists photobooth_transactions_date_idx on public.photobooth_transactions(transaction_date desc);
create index if not exists photobooth_transactions_customer_idx on public.photobooth_transactions(customer_id);
create index if not exists photobooth_payments_transaction_idx on public.photobooth_payments(transaction_id);
create index if not exists photobooth_journals_date_idx on public.photobooth_journals(journal_date desc);
create index if not exists photobooth_journal_lines_journal_idx on public.photobooth_journal_lines(journal_id);

-- Nama akun disamakan dengan migration agar menjalankan ulang kedua file
-- tidak membuat nama akun berganti-ganti.
-- is_contra: akun kontra (Diskon Penjualan = kontra pendapatan, saldo normal debit).
alter table public.photobooth_accounts add column if not exists is_contra boolean not null default false;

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

create table if not exists public.payment_methods (
    id uuid primary key default gen_random_uuid(),
    code text not null unique,
    name text not null,
    account_id uuid not null references public.photobooth_accounts(id),
    fee_percent numeric(14, 4) not null default 0 check (fee_percent >= 0),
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

-- Paket = ruang studio. Tarif per jam diambil dari studio_rooms.hourly_rate (satu sumber
-- kebenaran); harga transaksi dihitung database = tarif x durasi.
alter table public.photobooth_packages add column if not exists room_id uuid references public.studio_rooms(id);
create unique index if not exists photobooth_packages_room_key on public.photobooth_packages (room_id) where room_id is not null;

insert into public.photobooth_packages (code, name, description, duration_minutes, facilities, price, active, room_id)
select v.code, r.name, v.description, 60, 'Kapasitas ' || r.capacity || ' orang', r.hourly_rate, true, r.id
from (values
        ('CLASSIC', 'ROOM-01', 'Ruang studio untuk sesi kecil, kapasitas hingga 5 orang.'),
        ('BLOOM', 'ROOM-02', 'Ruang studio untuk keluarga atau grup, kapasitas hingga 10 orang.'),
        ('NOIR', 'ROOM-03', 'Ruang studio besar untuk acara, kapasitas hingga 30 orang.')
     ) as v(code, room_code, description)
join public.studio_rooms r on r.code = v.room_code
on conflict (code) do update
set name = excluded.name,
    description = excluded.description,
    duration_minutes = excluded.duration_minutes,
    facilities = excluded.facilities,
    price = excluded.price,
    room_id = excluded.room_id,
    active = true;

-- Paket lama tidak lagi ditawarkan. Dinonaktifkan (bukan dihapus) agar transaksi lama yang
-- memakainya tetap valid; reset-histori-transaksi.sql menghapusnya bila sudah tidak dipakai.
update public.photobooth_packages set active = false where code in ('REG', 'PREM');

-- Perubahan nama/tarif/kapasitas/status ruang otomatis menyalin ke paketnya.
create or replace function public.sync_package_from_room()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
    update public.photobooth_packages
    set name = new.name,
        price = new.hourly_rate,
        facilities = 'Kapasitas ' || new.capacity || ' orang',
        active = new.active
    where room_id = new.id;
    return null;
end;
$$;

drop trigger if exists studio_rooms_sync_package on public.studio_rooms;
create trigger studio_rooms_sync_package
after update of name, hourly_rate, capacity, active on public.studio_rooms
for each row execute function public.sync_package_from_room();

create sequence if not exists public.photobooth_transaction_sequence;
create sequence if not exists public.photobooth_payment_sequence;
create sequence if not exists public.photobooth_journal_sequence;

-- Nomor dokumen otomatis (TRX-/PAY-/JRN-). Tahun diambil dari tanggal dokumen.
create or replace function public.photobooth_set_transaction_number()
returns trigger
language plpgsql
set search_path = public
as $$
begin
    if new.transaction_number is null or btrim(new.transaction_number) = '' then
        new.transaction_number := 'TRX-' || to_char(coalesce(new.transaction_date, current_date), 'YYYY') || '-'
            || lpad(nextval('public.photobooth_transaction_sequence')::text, 5, '0');
    end if;
    return new;
end;
$$;

drop trigger if exists photobooth_set_transaction_number on public.photobooth_transactions;
create trigger photobooth_set_transaction_number
before insert on public.photobooth_transactions
for each row execute function public.photobooth_set_transaction_number();

create or replace function public.photobooth_set_payment_number()
returns trigger
language plpgsql
set search_path = public
as $$
begin
    if new.payment_number is null or btrim(new.payment_number) = '' then
        new.payment_number := 'PAY-' || to_char(coalesce(new.payment_date, current_date), 'YYYY') || '-'
            || lpad(nextval('public.photobooth_payment_sequence')::text, 5, '0');
    end if;
    return new;
end;
$$;

drop trigger if exists photobooth_set_payment_number on public.photobooth_payments;
create trigger photobooth_set_payment_number
before insert on public.photobooth_payments
for each row execute function public.photobooth_set_payment_number();

create or replace function public.photobooth_set_journal_number()
returns trigger
language plpgsql
set search_path = public
as $$
begin
    if new.journal_number is null or btrim(new.journal_number) = '' then
        new.journal_number := 'JRN-' || to_char(coalesce(new.journal_date, current_date), 'YYYY') || '-'
            || lpad(nextval('public.photobooth_journal_sequence')::text, 5, '0');
    end if;
    return new;
end;
$$;

drop trigger if exists photobooth_set_journal_number on public.photobooth_journals;
create trigger photobooth_set_journal_number
before insert on public.photobooth_journals
for each row execute function public.photobooth_set_journal_number();

-- ===================== Promo / aturan diskon =====================
-- Diskon hanya boleh berasal dari promo resmi yang ditetapkan owner. Admin memilih promo,
-- database yang menghitung potongannya. Owner tetap dapat memberi diskon manual.
create table if not exists public.discount_rules (
    id uuid primary key default gen_random_uuid(),
    code text not null unique check (code = upper(trim(code)) and code <> ''),
    name text not null,
    kind text not null check (kind in ('percent', 'amount')),
    value numeric(14, 2) not null check (value > 0),
    min_duration_minutes integer not null default 0 check (min_duration_minutes >= 0),
    valid_from date,
    valid_until date,
    active boolean not null default true,
    created_at timestamptz not null default now(),
    check (kind <> 'percent' or value <= 100),
    check (valid_until is null or valid_from is null or valid_from <= valid_until)
);

insert into public.discount_rules (code, name, kind, value, min_duration_minutes)
values
    ('PELAJAR', 'Pelajar / mahasiswa (tunjukkan kartu)', 'percent', 10, 0),
    ('LOYAL', 'Pelanggan setia (sesi ke-3 dan seterusnya)', 'percent', 5, 0),
    ('HEMAT3J', 'Hemat sesi 3 jam atau lebih', 'amount', 150000, 180)
on conflict (code) do nothing;

-- Trigger versi lama (sinkronisasi pembayaran & jurnal langsung ke tabel) diganti oleh
-- migration 202612060004. Dibuang di sini agar menjalankan ulang schema.sql tidak
-- memasangnya kembali dan menyebabkan jurnal ganda.
drop trigger if exists photobooth_sync_transaction_payment_insert on public.photobooth_payments;
drop trigger if exists photobooth_sync_transaction_payment_update on public.photobooth_payments;
drop trigger if exists photobooth_record_payment_journal on public.photobooth_payments;
drop trigger if exists photobooth_recognize_service_revenue on public.photobooth_transactions;
drop function if exists public.photobooth_sync_transaction_payment();
drop function if exists public.photobooth_record_payment_journal();
drop function if exists public.photobooth_recognize_service_revenue();

-- ===================== RLS modul pendapatan =====================

alter table public.photobooth_packages enable row level security;
alter table public.photobooth_addons enable row level security;
alter table public.photobooth_accounts enable row level security;
alter table public.photobooth_transactions enable row level security;
alter table public.photobooth_transaction_addons enable row level security;
alter table public.photobooth_payments enable row level security;
alter table public.photobooth_journals enable row level security;
alter table public.photobooth_journal_lines enable row level security;
alter table public.payment_methods enable row level security;

-- ===================== Pengajuan (admin -> owner) =====================
-- Admin tidak dapat membatalkan transaksi atau mengoreksi data sendiri; admin mengajukan,
-- owner menyetujui/menolak. Semua pengajuan dan keputusannya tersimpan sebagai jejak audit.
create table if not exists public.approval_requests (
    id uuid primary key default gen_random_uuid(),
    transaction_id uuid not null references public.photobooth_transactions(id),
    kind text not null check (kind in ('cancel', 'correction')),
    settlement text check (settlement in ('refund', 'forfeit')),
    reason text not null check (char_length(trim(reason)) >= 5),
    status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
    requested_by text,
    requested_at timestamptz not null default now(),
    decided_by text,
    decided_at timestamptz,
    decision_note text,
    check ((kind = 'cancel') = (settlement is not null))
);
create index if not exists approval_requests_status_idx on public.approval_requests (status, requested_at desc);
create unique index if not exists approval_requests_one_pending
    on public.approval_requests (transaction_id, kind) where status = 'pending';

alter table public.app_users enable row level security;
alter table public.app_settings enable row level security;
alter table public.discount_rules enable row level security;
alter table public.approval_requests enable row level security;

-- Membuang SEMUA policy lama pada tabel aplikasi lalu memasang policy per peran.
-- Dipanggil di akhir schema.sql dan di akhir migration, sehingga urutan menjalankan file
-- tidak pernah meninggalkan policy lama yang lebih longgar.
--
--  Tabel                                   owner            admin
--  customers                               semua            baca, tambah, ubah
--  photobooth_transactions                 semua            baca, tambah, ubah (dibatasi trigger)
--  photobooth_payments                     semua            baca, tambah
--  approval_requests                       semua            baca & tambah miliknya sendiri
--  photobooth_journals / _lines            baca             baca jurnal transaksi & pembayaran saja
--  ruang, paket, add-on, akun, metode,     semua            baca
--    promo, pengaturan
--  app_users                               semua            baca baris sendiri
--  accounting_periods, reservations,       semua            -
--    payments (arsip)
create or replace function public.kilas_apply_admin_policies()
returns void
language plpgsql
set search_path = public
as $$
declare
    v_table text;
    v_policy record;
begin
    foreach v_table in array array[
        'customers', 'studio_rooms', 'reservations', 'payments',
        'photobooth_packages', 'photobooth_addons', 'photobooth_accounts', 'photobooth_transactions',
        'photobooth_transaction_addons', 'photobooth_payments', 'photobooth_journals', 'photobooth_journal_lines',
        'payment_methods', 'accounting_periods', 'app_settings', 'app_users', 'discount_rules', 'approval_requests'
    ] loop
        continue when to_regclass('public.' || v_table) is null;
        execute format('alter table public.%I enable row level security', v_table);
        for v_policy in select policyname from pg_policies where schemaname = 'public' and tablename = v_table loop
            execute format('drop policy %I on public.%I', v_policy.policyname, v_table);
        end loop;

        -- Owner: akses penuh, kecuali jurnal yang hanya dapat dibaca (ditulis lewat fungsi posting).
        if v_table in ('photobooth_journals', 'photobooth_journal_lines') then
            execute format('create policy "Owner read" on public.%I for select to authenticated using (public.is_owner())', v_table);
        else
            execute format('create policy "Owner full access" on public.%I for all to authenticated using (public.is_owner()) with check (public.is_owner())', v_table);
        end if;

        -- Admin
        if v_table in ('studio_rooms', 'photobooth_packages', 'photobooth_addons', 'photobooth_accounts',
                       'photobooth_transaction_addons', 'payment_methods', 'app_settings', 'discount_rules') then
            execute format('create policy "Staff read" on public.%I for select to authenticated using (public.is_app_user())', v_table);
        elsif v_table in ('customers', 'photobooth_transactions') then
            execute format('create policy "Staff read" on public.%I for select to authenticated using (public.is_app_user())', v_table);
            execute format('create policy "Staff insert" on public.%I for insert to authenticated with check (public.is_app_user())', v_table);
            execute format('create policy "Staff update" on public.%I for update to authenticated using (public.is_app_user()) with check (public.is_app_user())', v_table);
        elsif v_table = 'photobooth_payments' then
            execute 'create policy "Staff read" on public.photobooth_payments for select to authenticated using (public.is_app_user())';
            execute 'create policy "Staff insert" on public.photobooth_payments for insert to authenticated with check (public.is_app_user())';
        elsif v_table = 'approval_requests' then
            execute $p$create policy "Staff own requests" on public.approval_requests for select to authenticated
                using (public.is_app_user() and requested_by = lower(auth.jwt() ->> 'email'))$p$;
            execute $p$create policy "Staff create request" on public.approval_requests for insert to authenticated
                with check (public.is_app_user())$p$;
        elsif v_table = 'photobooth_journals' then
            execute $p$create policy "Staff read transaction journals" on public.photobooth_journals for select to authenticated
                using (public.is_app_user() and reference_type in ('photobooth_transaction', 'photobooth_payment'))$p$;
        elsif v_table = 'photobooth_journal_lines' then
            execute $p$create policy "Staff read transaction journal lines" on public.photobooth_journal_lines for select to authenticated
                using (public.is_app_user() and exists (
                    select 1 from public.photobooth_journals j
                    where j.id = journal_id and j.reference_type in ('photobooth_transaction', 'photobooth_payment')))$p$;
        elsif v_table = 'app_users' then
            execute $p$create policy "Staff read self" on public.app_users for select to authenticated
                using (email = lower(auth.jwt() ->> 'email'))$p$;
        end if;
    end loop;
end;
$$;

select public.kilas_apply_admin_policies();

-- ===================== Grant PostgREST =====================

grant usage on schema public to authenticated;
grant select, insert, update, delete on public.customers, public.studio_rooms to authenticated;
grant select, update on public.app_settings to authenticated;
grant select, insert, update, delete on public.app_users, public.discount_rules to authenticated;
grant select, insert, update on public.approval_requests to authenticated;
revoke all on public.app_users, public.app_settings, public.discount_rules, public.approval_requests from anon;
revoke execute on function public.kilas_apply_admin_policies() from public, anon, authenticated;
revoke execute on function public.list_user_names() from public, anon;
grant execute on function public.list_user_names(), public.is_admin(), public.is_app_user(), public.is_owner(), public.current_app_role(),
    public.is_owner_or_system(), public.today_wib() to authenticated;
grant select, insert, update, delete on
    public.photobooth_packages,
    public.photobooth_addons,
    public.photobooth_accounts,
    public.photobooth_transactions,
    public.photobooth_transaction_addons,
    public.photobooth_payments,
    public.payment_methods
    to authenticated;

revoke insert, update, delete on public.photobooth_journals, public.photobooth_journal_lines from anon, authenticated;
grant select on public.photobooth_journals, public.photobooth_journal_lines to authenticated;

grant usage, select on sequence
    public.photobooth_transaction_sequence,
    public.photobooth_payment_sequence,
    public.photobooth_journal_sequence
    to authenticated;
