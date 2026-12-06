-- Diagnosa test B10 (tarif pajak 0 tidak diterapkan). Tidak mengubah data: diakhiri rollback.
-- Jalankan seluruh isi file ini di SQL Editor, lalu kirim tabel hasilnya.
begin;

create temporary table diag (no serial, langkah text, nilai text) on commit drop;
grant all on diag to authenticated;
grant usage on sequence diag_no_seq to authenticated;

-- Semua trigger pada tabel transaksi (trigger sisa versi lama akan terlihat di sini).
insert into diag (langkah, nilai)
select 'trigger transaksi', string_agg(t.tgname || ' -> ' || p.proname, ', ' order by t.tgname)
from pg_trigger t join pg_proc p on p.oid = t.tgfoid
where t.tgrelid = 'public.photobooth_transactions'::regclass and not t.tgisinternal;

insert into diag (langkah, nilai)
select 'trigger app_settings', coalesce(string_agg(t.tgname, ', '), '(tidak ada)')
from pg_trigger t where t.tgrelid = 'public.app_settings'::regclass and not t.tgisinternal;

insert into diag (langkah, nilai)
select 'fungsi yang menulis tax_amount', string_agg(p.proname, ', ' order by p.proname)
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'public' and p.prosrc ilike '%tax_amount%';

insert into diag (langkah, nilai)
select 'set_photobooth_tax membaca app_settings', (prosrc ilike '%from public.app_settings%')::text
from pg_proc where proname = 'set_photobooth_tax';

insert into diag (langkah, nilai)
select 'policy app_settings', string_agg(policyname || ' (' || cmd || ')', ', ')
from pg_policies where schemaname = 'public' and tablename = 'app_settings';

insert into diag (langkah, nilai) select 'jumlah baris app_settings', count(*)::text from public.app_settings;
insert into diag (langkah, nilai) select 'tarif pajak tersimpan', tax_rate::text from public.app_settings;

-- Ulangi langkah test B10 sebagai owner uji.
update public.app_users set role = 'admin' where role = 'owner';
insert into public.app_users (email, full_name, role) values ('owner.diag@kilas.local', 'Owner Diag', 'owner')
on conflict (email) do update set role = 'owner', active = true;
insert into public.customers (full_name, phone) values ('Pelanggan Diag', '000-diag-0001') on conflict do nothing;

set local role authenticated;
select set_config('request.jwt.claims',
  '{"sub":"11111111-1111-1111-1111-111111111111","email":"owner.diag@kilas.local","role":"authenticated"}', true);

do $$
declare
  v_rows int;
  v_trx public.photobooth_transactions%rowtype;
begin
  insert into diag (langkah, nilai) values
    ('email sesi', coalesce(auth.jwt() ->> 'email', '(kosong)')),
    ('is_owner()', public.is_owner()::text);
  update public.app_settings set tax_rate = 0 where id;
  get diagnostics v_rows = row_count;
  insert into diag (langkah, nilai) values
    ('baris app_settings terupdate', v_rows::text),
    ('tarif pajak setelah update', (select tax_rate::text from public.app_settings));
  insert into public.photobooth_transactions
    (customer_id, package_id, event_type, duration_minutes, package_price, total_amount, transaction_date, event_start)
  values ((select id from public.customers where phone = '000-diag-0001'),
          (select id from public.photobooth_packages where code = 'BLOOM'),
          'DIAG', 90, 0, 0, public.today_wib() - 801, now() - interval '800 days')
  returning * into v_trx;
  insert into diag (langkah, nilai) values
    ('hasil transaksi (harga / pajak / total)', v_trx.package_price || ' / ' || v_trx.tax_amount || ' / ' || v_trx.total_amount);
end $$;

reset role;
select langkah, nilai from diag order by no;
rollback;
