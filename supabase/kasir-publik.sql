-- =====================================================================
-- BYNAD DRINK: kasir publik (/kasir) tanpa login - VERSI FINAL
-- Jalankan di Supabase Dashboard > SQL Editor > New query > Run.
--
-- Aman:
--  * Seluruh skrip berjalan dalam satu transaksi. Jika ada yang tidak cocok
--    dengan database Anda, semua dibatalkan dan tidak ada yang berubah.
--  * Tidak menghapus / mengubah tabel products, inventory, profiles, sales,
--    fungsi create_sale, adjust_inventory, ataupun sistem login (auth).
--  * Boleh dijalankan ulang.
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1. PEMERIKSAAN AWAL: pastikan struktur tabel cocok dengan yang dipakai
--    website (products.name/active, inventory.item_key/quantity,
--    profiles.id/role) dan stok cup & straw tersedia.
-- ---------------------------------------------------------------------
do $$
declare
  v_missing text;
begin
  select string_agg(r.t || '.' || r.c, ', ') into v_missing
  from (values
    ('products', 'id'), ('products', 'name'), ('products', 'active'),
    ('inventory', 'item_key'), ('inventory', 'quantity'),
    ('profiles', 'id'), ('profiles', 'role')
  ) as r(t, c)
  where not exists (
    select 1 from information_schema.columns ic
    where ic.table_schema = 'public' and ic.table_name = r.t and ic.column_name = r.c
  );
  if v_missing is not null then
    raise exception 'Struktur database tidak cocok. Kolom tidak ditemukan: %. Tidak ada perubahan yang disimpan.', v_missing;
  end if;

  select string_agg(k, ', ') into v_missing
  from unnest(array['cup', 'straw']) as k
  where not exists (select 1 from public.inventory i where i.item_key::text = k);
  if v_missing is not null then
    raise exception 'Baris stok tidak ditemukan di tabel inventory: %. Tidak ada perubahan yang disimpan.', v_missing;
  end if;
end;
$$;

-- ---------------------------------------------------------------------
-- 2. TABEL TRANSAKSI KASIR PUBLIK (terpisah dari tabel sales milik pemilik)
-- ---------------------------------------------------------------------
create table if not exists public.kasir_transactions (
  id uuid primary key default gen_random_uuid(),
  receipt_no text not null unique,
  client_ref uuid not null unique,
  items jsonb not null,
  total_qty integer not null check (total_qty > 0),
  total integer not null check (total >= 0),
  paid integer not null check (paid >= 0),
  change integer not null check (change >= 0),
  payment_method text not null check (payment_method in ('Tunai','Transfer','QRIS')),
  created_at timestamptz not null default now()
);
create index if not exists kasir_transactions_created_at_idx
  on public.kasir_transactions (created_at desc);

-- Tidak ada yang boleh insert/update/delete langsung. Transaksi baru HANYA
-- lewat fungsi kasir_create_sale (yang memvalidasi semuanya di server).
alter table public.kasir_transactions enable row level security;
revoke all on public.kasir_transactions from public, anon, authenticated;
grant select on public.kasir_transactions to authenticated;

-- ---------------------------------------------------------------------
-- 3. HANYA PEMILIK (profiles.role = 'owner') YANG BISA MELIHAT RIWAYAT
-- ---------------------------------------------------------------------
create or replace function public.kasir_is_owner()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role::text = 'owner'
  );
$$;
revoke all on function public.kasir_is_owner() from public, anon;
grant execute on function public.kasir_is_owner() to authenticated;

drop policy if exists "Pengguna toko dapat melihat transaksi kasir" on public.kasir_transactions;
drop policy if exists "Hanya pemilik dapat melihat transaksi kasir" on public.kasir_transactions;
create policy "Hanya pemilik dapat melihat transaksi kasir"
  on public.kasir_transactions for select to authenticated
  using (public.kasir_is_owner());

-- ---------------------------------------------------------------------
-- 4. PEMBATAS PERMINTAAN (anti spam). Tabel internal, tidak bisa dibaca
--    siapa pun dari website. Alamat IP hanya disimpan dalam bentuk hash.
-- ---------------------------------------------------------------------
create table if not exists public.kasir_rate_limit (
  ip_hash text not null,
  window_start timestamptz not null,
  hits integer not null default 0,
  primary key (ip_hash, window_start)
);
alter table public.kasir_rate_limit enable row level security;
revoke all on public.kasir_rate_limit from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 5. DAFTAR MENU UNTUK HALAMAN KASIR (hanya nama, tanpa harga modal)
-- ---------------------------------------------------------------------
create or replace function public.kasir_menu()
returns table (name text)
language sql
stable
security definer
set search_path = public
as $$
  select p.name::text from public.products p
  where p.active = true
  order by p.name
  limit 50;
$$;

-- ---------------------------------------------------------------------
-- 6. SIMPAN TRANSAKSI KASIR PUBLIK
--    * Harga dihitung di server: Rp10.000 per minuman (tidak bisa diakali).
--    * Idempoten: kirim ulang dengan client_ref sama tidak membuat dobel.
--    * Batas: 15 transaksi/menit per perangkat, 300 transaksi/jam total.
--    * Stok cup & straw dikunci lalu dicek; transaksi ditolak jika stok
--      tidak cukup, sehingga stok tidak pernah minus.
-- ---------------------------------------------------------------------
create or replace function public.kasir_create_sale(
  p_client_ref uuid,
  p_payment_method text,
  p_paid integer,
  p_items jsonb
)
returns public.kasir_transactions
language plpgsql
security definer
set search_path = public
as $$
declare
  v_price constant integer := 10000;
  v_existing public.kasir_transactions;
  v_result public.kasir_transactions;
  v_item jsonb;
  v_clean jsonb := '[]'::jsonb;
  v_name text;
  v_qty integer;
  v_total_qty integer := 0;
  v_total integer;
  v_paid integer;
  v_ip text;
  v_hits integer;
  v_cup numeric;
  v_straw numeric;
begin
  if p_client_ref is null then
    raise exception 'Referensi transaksi tidak valid.';
  end if;

  -- Transaksi yang sudah pernah tersimpan dikembalikan apa adanya.
  select * into v_existing from public.kasir_transactions where client_ref = p_client_ref;
  if found then
    return v_existing;
  end if;

  -- Pembatas per perangkat (berdasarkan IP dari header permintaan).
  begin
    v_ip := split_part(coalesce(
      current_setting('request.headers', true)::json->>'x-forwarded-for',
      current_setting('request.headers', true)::json->>'x-real-ip',
      'unknown'), ',', 1);
  exception when others then
    v_ip := 'unknown';
  end;

  insert into public.kasir_rate_limit as rl (ip_hash, window_start, hits)
  values (md5('bynad:' || btrim(v_ip)), date_trunc('minute', now()), 1)
  on conflict (ip_hash, window_start) do update set hits = rl.hits + 1
  returning hits into v_hits;

  if v_hits > 15 then
    raise exception 'Terlalu banyak transaksi dalam satu menit. Tunggu sebentar lalu coba lagi.';
  end if;

  if (select count(*) from public.kasir_transactions where created_at > now() - interval '1 hour') >= 300 then
    raise exception 'Batas transaksi per jam tercapai. Hubungi pemilik toko.';
  end if;

  -- Bersihkan catatan pembatas lama.
  delete from public.kasir_rate_limit where window_start < now() - interval '1 day';

  -- Validasi isi pesanan.
  if p_payment_method is null or p_payment_method not in ('Tunai','Transfer','QRIS') then
    raise exception 'Metode pembayaran tidak valid.';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array'
     or jsonb_array_length(p_items) = 0 or jsonb_array_length(p_items) > 30 then
    raise exception 'Isi keranjang tidak valid.';
  end if;

  for v_item in select * from jsonb_array_elements(p_items) loop
    if jsonb_typeof(v_item) <> 'object' then
      raise exception 'Isi keranjang tidak valid.';
    end if;
    v_name := regexp_replace(btrim(coalesce(v_item->>'name', '')), '\s+', ' ', 'g');
    -- Hanya huruf, angka, spasi, dan tanda baca sederhana (mencegah sisipan kode).
    if v_name !~ '^[A-Za-z0-9 .,&()/+-]{1,60}$' then
      raise exception 'Nama menu tidak valid. Gunakan huruf dan angka saja.';
    end if;
    if coalesce(v_item->>'qty', '') !~ '^[0-9]{1,3}$' then
      raise exception 'Jumlah pesanan tidak valid.';
    end if;
    v_qty := (v_item->>'qty')::integer;
    if v_qty < 1 or v_qty > 100 then
      raise exception 'Jumlah per menu harus 1 sampai 100.';
    end if;
    v_total_qty := v_total_qty + v_qty;
    v_clean := v_clean || jsonb_build_array(jsonb_build_object(
      'name', v_name, 'qty', v_qty, 'unit_price', v_price, 'subtotal', v_qty * v_price));
  end loop;

  if v_total_qty > 200 then
    raise exception 'Maksimal 200 gelas per transaksi.';
  end if;

  v_total := v_total_qty * v_price;
  v_paid := case when p_payment_method = 'Tunai' then coalesce(p_paid, 0) else v_total end;
  if v_paid < v_total then
    raise exception 'Uang diterima belum cukup.';
  end if;
  if v_paid > 10000000 then
    raise exception 'Nominal uang diterima tidak wajar.';
  end if;

  -- Kunci baris stok agar dua kasir bersamaan tidak membuat stok minus.
  select quantity into v_cup from public.inventory where item_key::text = 'cup' for update;
  select quantity into v_straw from public.inventory where item_key::text = 'straw' for update;

  if coalesce(v_cup, 0) < v_total_qty then
    raise exception 'Stok cup tidak cukup (sisa %). Minta pemilik menambah stok.', coalesce(v_cup, 0);
  end if;
  if coalesce(v_straw, 0) < v_total_qty then
    raise exception 'Stok sedotan tidak cukup (sisa %). Minta pemilik menambah stok.', coalesce(v_straw, 0);
  end if;

  insert into public.kasir_transactions
    (receipt_no, client_ref, items, total_qty, total, paid, change, payment_method)
  values (
    'BYN-' || to_char(now() at time zone 'Asia/Jakarta', 'YYMMDD-HH24MISS')
      || '-' || upper(substr(replace(p_client_ref::text, '-', ''), 1, 8)),
    p_client_ref, v_clean, v_total_qty, v_total, v_paid, v_paid - v_total, p_payment_method
  )
  returning * into v_result;

  -- Cup dan sedotan berkurang 1 per gelas, sama seperti kasir pemilik.
  update public.inventory
     set quantity = quantity - v_total_qty
   where item_key::text in ('cup', 'straw');

  return v_result;
end;
$$;

-- ---------------------------------------------------------------------
-- 7. HAK AKSES FUNGSI
-- ---------------------------------------------------------------------
revoke all on function public.kasir_menu() from public;
revoke all on function public.kasir_create_sale(uuid, text, integer, jsonb) from public;
grant execute on function public.kasir_menu() to anon, authenticated;
grant execute on function public.kasir_create_sale(uuid, text, integer, jsonb) to anon, authenticated;

commit;

-- Muat ulang cache API Supabase agar fungsi baru langsung dikenali.
notify pgrst, 'reload schema';
