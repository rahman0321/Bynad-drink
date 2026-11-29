-- BYNAD DRINK: kasir publik (/kasir) tanpa login.
-- Jalankan SEKALI di Supabase Dashboard > SQL Editor > New query > Run.
-- Aman dijalankan ulang. Tidak mengubah atau menghapus tabel/data yang sudah ada.

create extension if not exists pgcrypto;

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

alter table public.kasir_transactions enable row level security;
revoke all on public.kasir_transactions from public, anon, authenticated;
grant select on public.kasir_transactions to authenticated;

-- Cek peran pemilik dari tabel profiles yang sudah ada (tanpa mengubah sistem login).
create or replace function public.kasir_is_owner()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'owner');
$$;
revoke all on function public.kasir_is_owner() from public, anon;
grant execute on function public.kasir_is_owner() to authenticated;

drop policy if exists "Pengguna toko dapat melihat transaksi kasir" on public.kasir_transactions;
drop policy if exists "Hanya pemilik dapat melihat transaksi kasir" on public.kasir_transactions;
create policy "Hanya pemilik dapat melihat transaksi kasir"
  on public.kasir_transactions for select to authenticated using (public.kasir_is_owner());

-- Daftar nama menu aktif untuk halaman kasir (tanpa harga modal).
create or replace function public.kasir_menu()
returns table (name text)
language sql
stable
security definer
set search_path = public
as $$
  select p.name::text from public.products p where p.active = true order by p.name;
$$;

-- Menyimpan transaksi kasir. Harga dihitung di server: Rp10.000 per minuman.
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
begin
  if p_client_ref is null then
    raise exception 'Referensi transaksi tidak valid.';
  end if;

  select * into v_existing from public.kasir_transactions where client_ref = p_client_ref;
  if found then
    return v_existing;
  end if;

  if p_payment_method not in ('Tunai','Transfer','QRIS') then
    raise exception 'Metode pembayaran tidak valid.';
  end if;

  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 or jsonb_array_length(p_items) > 30 then
    raise exception 'Isi keranjang tidak valid.';
  end if;

  for v_item in select * from jsonb_array_elements(p_items) loop
    v_name := btrim(coalesce(v_item->>'name', ''));
    if v_name = '' or length(v_name) > 60 then
      raise exception 'Nama menu tidak valid.';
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
  if v_paid < v_total or v_paid > 100000000 then
    raise exception 'Uang diterima belum cukup.';
  end if;

  insert into public.kasir_transactions (receipt_no, client_ref, items, total_qty, total, paid, change, payment_method)
  values (
    'BYN-' || to_char(now() at time zone 'Asia/Jakarta', 'YYMMDD-HH24MISS') || '-' || upper(substr(p_client_ref::text, 1, 4)),
    p_client_ref, v_clean, v_total_qty, v_total, v_paid, v_paid - v_total, p_payment_method
  )
  returning * into v_result;

  -- Cup dan sedotan berkurang 1 per gelas, sama seperti kasir pemilik.
  update public.inventory set quantity = quantity - v_total_qty where item_key in ('cup', 'straw');

  return v_result;
end;
$$;

revoke all on function public.kasir_menu() from public;
revoke all on function public.kasir_create_sale(uuid, text, integer, jsonb) from public;
grant execute on function public.kasir_menu() to anon, authenticated;
grant execute on function public.kasir_create_sale(uuid, text, integer, jsonb) to anon, authenticated;
